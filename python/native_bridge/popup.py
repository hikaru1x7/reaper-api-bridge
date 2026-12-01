"""Headless popup menu interception via temporary TrackPopupMenu IAT patching.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes
import time
from ctypes import wintypes as W

from .reaper_api import (
    DeleteExtState,
    MENUITEMINFOW,
    MSG,
    NS,
    ext,
    k32,
    pe_header,
    psapi,
    set_ext,
    u16,
    u32,
    u32at,
    u64,
)

TRACK = ctypes.WINFUNCTYPE(W.BOOL, ctypes.c_void_p, W.UINT, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)
TRACKEX = ctypes.WINFUNCTYPE(W.BOOL, ctypes.c_void_p, W.UINT, ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)

STARTING, WAITING, CHOSEN, NO_MATCH, AMBIGUOUS, DISABLED, LISTED, EXPIRED = range(8)


def read_menu(menu, prefix='', depth=0, items=None):
    items = [] if items is None else items
    if not menu or depth > 6:
        return items
    for index in range(max(0, u32.GetMenuItemCount(menu))):
        if len(items) >= 4000:
            break
        text = ctypes.create_unicode_buffer(512)
        info = MENUITEMINFOW(
            cbSize=ctypes.sizeof(MENUITEMINFOW),
            fMask=0x100 | 2 | 1 | 4 | 0x40,
            dwTypeData=ctypes.addressof(text),
            cch=511,
        )
        if not u32.GetMenuItemInfoW(menu, index, True, ctypes.byref(info)) or (info.fType & 0x800):
            continue
        name = '' if (info.fType & 0x100) else text.value
        path = prefix + ' > ' + name if prefix else name
        if info.hSubMenu:
            read_menu(info.hSubMenu, path, depth + 1, items)
        else:
            items.append((info.wID, info.fState, path))
    return items


def plain(text):
    """Normalize menu label for matching: lowercase ASCII, strip (&X), &, ..., U+2026, tab shortcuts."""
    source = text.split('\t')[0]
    out = []
    index = 0
    length = len(source)
    while index < length:
        char = source[index]
        if char == '(' and index + 3 < length and source[index + 1] == '&' and source[index + 2].isalnum() and source[index + 3] == ')':
            index += 4
        elif char == '&':
            index += 1
        elif source.startswith('...', index):
            index += 3
        elif char == '\u2026':
            index += 1
        elif char in ' \r\n':
            if out and out[-1] != ' ':
                out.append(' ')
            index += 1
        else:
            out.append(char.lower() if 'A' <= char <= 'Z' else char)
            index += 1
    return ''.join(out).rstrip(' ')


class Popup:
    def __init__(self):
        self.slots = []
        self.serial = 0
        self.armed = False
        user = k32.GetModuleHandleW('user32.dll')
        self.real = k32.GetProcAddress(user, b'TrackPopupMenu')
        self.realex = k32.GetProcAddress(user, b'TrackPopupMenuEx')
        self.call_real = TRACK(self.real)
        self.call_realex = TRACKEX(self.realex)
        self.hook = TRACK(
            lambda menu, flags, x, y, reserved, owner, rect: self.shown(
                menu, flags, owner, lambda: self.call_real(menu, flags, x, y, reserved, owner, rect)
            )
        )
        self.hookex = TRACKEX(
            lambda menu, flags, x, y, owner, params: self.shown(
                menu, flags, owner, lambda: self.call_realex(menu, flags, x, y, owner, params)
            )
        )

    def load(self, request):
        serial, command, timeout, text = request.split('\t', 3)
        self.serial = int(serial)
        command = int(command)
        self.wanted_id = max(command, 0)
        self.list_only = command < 0
        self.text = text
        self.status = WAITING
        self.chosen = 0
        self.menus = 0
        self.returned = 0
        self.chosen_path = ''
        self.items = []
        self.armed = True
        self.until = time.monotonic() + min(30000, max(100, int(timeout))) / 1000
        self.patch()
        self.publish()

    def patch(self):
        targets = {
            self.real: ctypes.cast(self.hook, ctypes.c_void_p).value,
            self.realex: ctypes.cast(self.hookex, ctypes.c_void_p).value,
        }
        modules = (ctypes.c_void_p * 2048)()
        needed = W.DWORD()
        if not psapi.EnumProcessModules(k32.GetCurrentProcess(), modules, ctypes.sizeof(modules), ctypes.byref(needed)):
            return
        for base in list(modules)[:min(2048, needed.value // 8)]:
            header = base and pe_header(base)
            if not header:
                continue
            optional = header + 24
            directory = optional + (112 if u16(optional) == 0x20B else 96)
            address, size = u32at(directory + 8), u32at(directory + 12)
            if not address or not size:
                continue
            descriptor = base + address
            while u32at(descriptor + 12):
                if ctypes.string_at(base + u32at(descriptor + 12)).lower() == b'user32.dll':
                    slot = base + u32at(descriptor + 16)
                    while u64(slot):
                        current_val = u64(slot)
                        if current_val in targets:
                            old = W.DWORD()
                            if k32.VirtualProtect(slot, 8, 0x04, ctypes.byref(old)):
                                ctypes.c_uint64.from_address(slot).value = targets[current_val]
                                k32.VirtualProtect(slot, 8, old.value, ctypes.byref(old))
                                self.slots.append((slot, current_val))
                        slot += 8
                descriptor += 20

    def unpatch(self):
        for slot, original in self.slots:
            old = W.DWORD()
            if k32.VirtualProtect(slot, 8, 0x04, ctypes.byref(old)):
                ctypes.c_uint64.from_address(slot).value = original
                k32.VirtualProtect(slot, 8, old.value, ctypes.byref(old))
        self.slots = []

    def publish(self, patched=None):
        lines = [
            '%d\t%s%s\t%s' % (
                item[0],
                'g' if item[1] & 3 else '',
                'c' if item[1] & 8 else '',
                item[2].replace('\n', ' '),
            )
            for item in self.items
        ]
        set_ext('popup_items', '\n'.join(lines))
        state_fields = (
            self.serial,
            self.status,
            self.chosen,
            self.menus,
            len(self.items),
            len(self.slots) if patched is None else patched,
            self.returned,
            self.chosen_path,
        )
        set_ext('popup_state', '\t'.join(str(v) for v in state_fields))

    def active(self):
        if not self.armed:
            return False
        if time.monotonic() < self.until:
            return True
        self.armed = False
        if self.status == WAITING:
            self.status = EXPIRED
        return False

    def finish(self, status):
        self.status = status
        self.armed = False
        patched = len(self.slots)
        self.unpatch()
        self.publish(patched)

    def shown(self, menu, flags, owner, original):
        try:
            if not self.active():
                return original()
            items = read_menu(menu)
            self.menus += 1
            self.items = items
            if self.list_only:
                self.finish(LISTED)
                return 0

            candidates = [plain(part) for part in self.text.split('\x1f') if plain(part)] if self.text else []
            exact_full = {c for c in candidates if ' > ' in c}
            exact_leaf = {c for c in candidates if ' > ' not in c}
            matches = []
            for item in items:
                if self.wanted_id > 0 and item[0] != self.wanted_id:
                    continue
                if candidates:
                    full_label = plain(item[2])
                    leaf_label = plain(item[2].rsplit(' > ', 1)[-1])
                    if full_label not in exact_full and leaf_label not in exact_leaf:
                        continue
                matches.append(item)
            if not matches:
                self.status = NO_MATCH
                self.publish()
                return 0
            if len(matches) > 1:
                self.finish(AMBIGUOUS)
                return 0

            item = matches[0]
            self.chosen_path = item[2]
            if item[1] & 3:
                self.finish(DISABLED)
                return 0

            self.chosen = item[0]
            self.returned = 1 if (flags & 0x100) else 0
            self.finish(CHOSEN)
            if flags & 0x100:
                return item[0]
            if owner and not (flags & 0x80):
                u32.PostMessageW(owner, 0x111, item[0], 0)
            return 1
        except Exception as error:
            self.armed = False
            self.unpatch()
            set_ext('popup_error', repr(error)[:400])
            return 0

    def run(self):
        """Dispatch messages while a popup request waits so REAPER builds the menu."""
        message = MSG()
        try:
            while True:
                request = ext('popup_request')
                if request and int(request.split('\t', 1)[0]) != self.serial:
                    self.load(request)
                stopped = ext('popup_stop') == str(self.serial)
                if stopped and self.armed:
                    self.armed = False
                    if self.status in (WAITING, NO_MATCH):
                        self.status = NO_MATCH if self.menus else EXPIRED
                if not self.active():
                    set_ext('popup_alive', '')
                    request = ext('popup_request')
                    if request and int(request.split('\t', 1)[0]) != self.serial:
                        continue
                    break
                set_ext('popup_alive', str(int(time.time())))
                while u32.PeekMessageW(ctypes.byref(message), None, 0, 0, 1):
                    if message.message == 0x12:
                        u32.PostQuitMessage(int(message.wParam))
                        self.armed = False
                        break
                    u32.TranslateMessage(ctypes.byref(message))
                    u32.DispatchMessageW(ctypes.byref(message))
                u32.MsgWaitForMultipleObjects(0, None, False, 15, 0x04FF)
        finally:
            patched = len(self.slots)
            self.unpatch()
            set_ext('popup_alive', '')
            if self.serial:
                self.publish(patched)
                if ext('popup_request').split('\t', 1)[0] == str(self.serial):
                    DeleteExtState(NS, b'popup_request', False)
