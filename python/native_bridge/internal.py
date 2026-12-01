"""Self-cleaning probes for REAPER extension-author and Cockos SDK entry points.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes
from ctypes import wintypes as W

from .reaper_api import (
    SOURCE_CHANNELS,
    SOURCE_LENGTH,
    SOURCE_RATE,
    api,
    current_project,
    delete_object,
    getapi,
    k32,
    method,
    pump,
    track_of,
    u32,
)

DIALOG_PROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_void_p, W.UINT, ctypes.c_size_t, ctypes.c_ssize_t)


def flat(text):
    return text.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ')


def child_texts(window):
    out = ''
    child = u32.GetWindow(window, 5)
    while child:
        text = ctypes.create_unicode_buffer(256)
        u32.GetWindowTextW(child, text, 256)
        out += '%d:%s\n' % (u32.GetDlgCtrlID(child), flat(text.value))
        child = u32.GetWindow(child, 2)
    return out


def menu_texts(menu):
    out = ''
    for index in range(min(64, max(0, u32.GetMenuItemCount(menu)))):
        text = ctypes.create_unicode_buffer(256)
        u32.GetMenuStringW(menu, index, text, 256, 0x400)
        out += '%d:%s\n' % (index, flat(text.value))
    return out


def module_file(module):
    path = ctypes.create_string_buffer(260)
    k32.GetModuleFileNameA(module, path, 260)
    return path.value.decode('mbcs', 'replace')


def silent_source(seconds):
    """Build an ISimpleMediaDecoder vtable returning silence for PCM_Source_CreateFromSimple."""
    keep = []
    state = {}
    P, I, Q, D, B = ctypes.c_void_p, ctypes.c_int, ctypes.c_int64, ctypes.c_double, ctypes.c_bool

    def make(length):
        block = (ctypes.c_void_p * 4)()
        block[0] = ctypes.addressof(table)
        keep.append(block)
        state[ctypes.addressof(block)] = {'open': 0, 'pos': 0, 'length': length}
        return ctypes.addressof(block)

    def read(this, buffer, length):
        item = state[this]
        count = max(0, min(length, item['length'] - item['pos']))
        if count > 0:
            ctypes.memset(buffer, 0, 16 * count)
        item['pos'] += count
        return count

    def info(this, text, text_size, kind, kind_size):
        if text and text_size > 0:
            ctypes.memmove(text, b'MCP silent decoder\0'[:text_size - 1] + b'\0', min(text_size, 19))
        if kind and kind_size > 0:
            ctypes.memmove(kind, b'MCP\0'[:kind_size - 1] + b'\0', min(kind_size, 4))

    name = ctypes.create_string_buffer(b'mcp-silence')
    kind_name = ctypes.create_string_buffer(b'MCPSILENT')
    functions = [
        ctypes.CFUNCTYPE(P, P, ctypes.c_uint)(lambda this, flags: this),
        ctypes.CFUNCTYPE(P, P)(lambda this: make(state[this]['length'])),
        ctypes.CFUNCTYPE(None, P, P, I, I, I)(lambda this, file, a, b, c: state[this].update(open=1, pos=0)),
        ctypes.CFUNCTYPE(None, P, B)(lambda this, full: state[this].update(open=0)),
        ctypes.CFUNCTYPE(P, P)(lambda this: ctypes.addressof(name)),
        ctypes.CFUNCTYPE(P, P)(lambda this: ctypes.addressof(kind_name)),
        ctypes.CFUNCTYPE(None, P, P, I, P, I)(info),
        ctypes.CFUNCTYPE(B, P)(lambda this: state[this]['open'] != 0),
        ctypes.CFUNCTYPE(I, P)(lambda this: 2),
        ctypes.CFUNCTYPE(I, P)(lambda this: 32),
        ctypes.CFUNCTYPE(D, P)(lambda this: 48000.0),
        ctypes.CFUNCTYPE(Q, P)(lambda this: state[this]['length']),
        ctypes.CFUNCTYPE(Q, P)(lambda this: state[this]['pos']),
        ctypes.CFUNCTYPE(None, P, Q)(lambda this, position: state[this].update(pos=max(0, position))),
        ctypes.CFUNCTYPE(I, P, P, I)(read),
        ctypes.CFUNCTYPE(I, P, I, P, P, P)(lambda this, call, a, b, c: 0),
    ]
    table = (ctypes.c_void_p * 16)(*[ctypes.cast(fn, ctypes.c_void_p).value for fn in functions])
    keep.extend(functions)
    keep.append(table)
    return make(int(seconds * 48000)), keep


def internal_request(payload):
    fields = payload.split('\t')
    op = fields[0]

    if op == 'rva' and len(fields) > 1:
        address = getapi(fields[1].encode())
        if not address:
            return '0\n'
        module = ctypes.c_void_p()
        if not k32.GetModuleHandleExA(4 | 2, address, ctypes.byref(module)):
            return '-1\n'
        return '1\n%s\t0x%x' % (module_file(module), address - module.value)

    if op == 'timer':
        register = api('plugin_register', ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p)
        ticks = [0]

        def tick():
            ticks[0] += 1

        callback = ctypes.CFUNCTYPE(None)(tick)
        added = register(b'timer', callback)
        try:
            pump(0.4)
        finally:
            removed = register(b'-timer', callback)
        return '1\n%d\t%d\t%d' % (added, removed, ticks[0])

    if op == 'bigbuf' and len(fields) > 1:
        track = track_of(current_project(), fields[1])
        if not track:
            return '0\n'
        small = ctypes.create_string_buffer(16)
        pointer = ctypes.c_void_p(ctypes.addressof(small))
        size = ctypes.c_int(16)
        token = api('realloc_cmd_register_buf', ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(
            ctypes.byref(pointer), ctypes.byref(size)
        )
        try:
            ok = api('GetTrackStateChunk', ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_bool)(
                track, pointer, size, False
            )
            head = ctypes.string_at(pointer.value)[:max(0, size.value)][:40].decode('utf-8', 'replace') if pointer.value else ''
            first = '%d\t%d\t%d\t%d\t%s' % (
                token, 1 if ok else 0, size.value, 1 if pointer.value != ctypes.addressof(small) else 0, flat(head)
            )
            wanted = size.value + 4096
            grown = api('realloc_cmd_ptr', ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)(
                ctypes.byref(pointer), ctypes.byref(size), wanted
            )
            return '1\n%s\t%d\t%d\t%d' % (first, 1 if grown else 0, wanted, size.value)
        finally:
            api('realloc_cmd_clear', None, ctypes.c_int)(token)

    if op == 'screenset' and len(fields) > 1:
        mark = ctypes.create_string_buffer(2)
        identity = ctypes.create_string_buffer(b'reaper_control_native_trial')
        if fields[1] == 'new':
            cb_type = ctypes.CFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)
            callback = cb_type(lambda a, b, c, d, e: 0)
            api('screenset_registerNew', None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(identity, callback, mark)
        else:
            cb_type = ctypes.CFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)
            callback = cb_type(lambda a, b, c, d: 0)
            api('screenset_register', None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(identity, callback, mark)
        api('screenset_unregisterByParam', None, ctypes.c_void_p)(mark)
        return '1\nregistered\t%s\tunregistered' % fields[1]

    if op == 'localize_menu' and len(fields) > 2:
        localize = api('__localizeMenu', None, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p)
        menu = u32.LoadMenuW(k32.GetModuleHandleW(None), int(fields[2]))
        if not menu:
            return '0\n'
        try:
            shown = u32.GetSubMenu(menu, 0) or menu
            before = menu_texts(shown)
            localize(fields[1].encode(), menu, int(fields[2]))
            return '1\nbefore\n' + before + 'after\n' + menu_texts(shown)
        finally:
            u32.DestroyMenu(menu)

    if op == 'localize_dialog' and len(fields) > 2:
        number_id = int(fields[2])
        instance = k32.GetModuleHandleW(None)
        quiet = DIALOG_PROC(lambda window, message, wparam, lparam: 1 if message == 0x110 else 0)
        parent = u32.CreateWindowExW(0, 'STATIC', '', 0x80000000, 0, 0, 400, 300, None, None, instance, None)
        if not parent:
            return '-1\n'
        window = None
        try:
            before = ''
            if fields[1] == 'prepare':
                pointers = (ctypes.c_void_p * 5)()
                procedure = api(
                    '__localizePrepareDialog', ctypes.c_void_p,
                    ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                    ctypes.c_ssize_t, ctypes.c_void_p, ctypes.c_int,
                )(b'', instance, number_id, quiet, 0, pointers, 5)
                window = u32.CreateDialogParamW(
                    instance, number_id, parent,
                    procedure or ctypes.cast(quiet, ctypes.c_void_p).value,
                    ctypes.addressof(pointers) if procedure else 0,
                )
                out = 'prepared\t%s\n' % ('1' if procedure else '0')
            else:
                window = u32.CreateDialogParamW(instance, number_id, parent, ctypes.cast(quiet, ctypes.c_void_p).value, 0)
                if window:
                    before = child_texts(window)
                    api('__localizeInitializeDialog', None, ctypes.c_void_p, ctypes.c_char_p)(
                        window, ('DLG_%d' % number_id).encode()
                    )
                out = 'initialized\n'
            if not window:
                return '0\n'
            out += 'visible\t%d\n' % (1 if u32.IsWindowVisible(window) else 0)
            if before:
                out += 'before\n' + before + 'after\n'
            return '1\n' + out + child_texts(window)
        finally:
            if window:
                u32.DestroyWindow(window)
            u32.DestroyWindow(parent)

    if op == 'mpeg' and len(fields) > 1:
        try:
            stream = open(fields[1], 'rb')
        except OSError:
            return '0\n'
        with stream:
            decoder = api('CreateMPEGdecoder', ctypes.c_void_p)()
            if not decoder:
                return '-1\n'
            frames = runs = 0
            end = False
            available = ctypes.c_int(0)
            for _ in range(4000):
                if frames >= 4096:
                    break
                if not end and method(decoder, 1, ctypes.c_bool)(decoder):
                    chunk = stream.read(4096)
                    if chunk:
                        method(decoder, 2, None, ctypes.c_char_p, ctypes.c_int)(decoder, chunk, len(chunk))
                    else:
                        end = True
                result = method(decoder, 7, ctypes.c_int)(decoder)
                runs += 1
                if result < 0:
                    break
                available.value = 0
                output = method(decoder, 3, ctypes.c_void_p, ctypes.c_void_p)(decoder, ctypes.byref(available))
                if output and available.value > 0:
                    frames += available.value
                    method(decoder, 4, None, ctypes.c_int)(decoder, available.value)
                elif end:
                    break
            out = '%d\t%d\t%d\t%d\t%d' % (
                method(decoder, 8, ctypes.c_int)(decoder),
                method(decoder, 9, ctypes.c_int)(decoder),
                method(decoder, 6, ctypes.c_int)(decoder),
                frames,
                runs,
            )
            delete_object(decoder)
            return '1\n' + out

    if op == 'mp3meta' and len(fields) > 1:
        source = api('mp3__createMetadataSource', ctypes.c_void_p, ctypes.c_char_p)(fields[1].encode('utf-8'))
        if not source:
            return '0\n'
        out = '%.17g\t%d\t%.17g' % (
            method(source, SOURCE_LENGTH, ctypes.c_double)(source),
            method(source, SOURCE_CHANNELS, ctypes.c_int)(source),
            method(source, SOURCE_RATE, ctypes.c_double)(source),
        )
        delete_object(source)
        return '1\n' + out

    if op == 'vac':
        empty = (ctypes.c_ushort * 1)(0)
        api('vac_createGroupsFromTab', None, ctypes.c_void_p)(empty)
        return '1\ncalled\tempty'

    if op == 'simple' and len(fields) > 1:
        seconds = float(fields[1])
        if not 0 < seconds <= 60:
            return '0\n'
        decoder, keep = silent_source(seconds)
        source = api('PCM_Source_CreateFromSimple', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p)(
            decoder, b'mcp-silence'
        )
        if not source:
            return '0\n'
        out = '%.17g\t%d\t%.17g' % (
            method(source, SOURCE_LENGTH, ctypes.c_double)(source),
            method(source, SOURCE_CHANNELS, ctypes.c_int)(source),
            method(source, SOURCE_RATE, ctypes.c_double)(source),
        )
        delete_object(source)
        del keep
        return '1\n' + out

    return '0\n'
