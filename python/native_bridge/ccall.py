"""Typed C++ SDK dispatcher for public REAPER functions called via plugin_getapi.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes

from .popup import EXPIRED, NO_MATCH, WAITING, Popup
from .reaper_api import (
    MENUITEMINFOA,
    MSG,
    api,
    getapi,
    k32,
    own_window,
    u32,
    virtual_call,
)

WIDTH = {'q': 8, 'd': 8, 'i': 4, 'f': 4, 'u': 1, 'c': 1}
CTYPE = {'q': ctypes.c_int64, 'd': ctypes.c_double, 'i': ctypes.c_int32, 'f': ctypes.c_float, 'u': ctypes.c_uint8}
COMPARE = {'i32': ctypes.c_int32, 'i64': ctypes.c_int64, 'f64': ctypes.c_double, 'f32': ctypes.c_float, 'u8': ctypes.c_uint8}
COMPARATOR = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)


def format_number(value, kind):
    if kind == 'd':
        return '%.17g' % value
    if kind == 'f':
        return '%.9g' % value
    return str(value)


def read_first_level_menu(menu):
    out = []
    for index in range(min(2000, max(0, u32.GetMenuItemCount(menu)))):
        text = ctypes.create_string_buffer(512)
        info = MENUITEMINFOA(
            cbSize=ctypes.sizeof(MENUITEMINFOA),
            fMask=2 | 4 | 0x40 | 0x100,
            dwTypeData=ctypes.addressof(text),
            cch=511,
        )
        u32.GetMenuItemInfoA(menu, index, True, ctypes.byref(info))
        out.append('%d:%s:%s' % (ctypes.c_int32(info.wID).value, '1' if info.hSubMenu else '0', text.value.hex()))
    return ','.join(out)


def release_slot(slot):
    """Release an owned C++ object returned earlier in the same ccall batch."""
    if not slot['owned'] or slot['released'] or not slot['ptr']:
        return False
    slot['released'] = True
    kind = slot['type']
    if slot['destroyer']:
        address = getapi(slot['destroyer'].encode())
        if address:
            ctypes.CFUNCTYPE(None, ctypes.c_void_p)(address)(slot['ptr'])
    elif kind == 'midi_Input*':
        virtual_call(slot['ptr'], 7)
    elif kind == 'midi_Output*':
        virtual_call(slot['ptr'], 5)
    elif kind == 'MIDI_eventlist*':
        api('MIDI_eventlist_Destroy', None, ctypes.c_void_p)(slot['ptr'])
    elif kind in (
        'PCM_sink*',
        'REAPER_PeakBuild_Interface*',
        'REAPER_PeakGet_Interface*',
        'REAPER_Resample_Interface*',
        'IReaperPitchShift*',
    ):
        virtual_call(slot['ptr'], 0, 1)
    return True


def _decode_argument(argument, position, project, validate, slots, keep, arrays, menus):
    kind = argument[:1] or '?'
    text = argument[2:]
    ctype = ctypes.c_uint64

    if kind == 'i':
        value = int(text) & 0xFFFFFFFFFFFFFFFF
    elif kind == 'd':
        value, ctype = float(text), ctypes.c_double
    elif kind == 'f':
        value, ctype = float(text), ctypes.c_float
    elif kind == 'n':
        value = 0
    elif kind == 's':
        keep.append(ctypes.create_string_buffer(bytes.fromhex(text)))
        value = ctypes.addressof(keep[-1])
    elif kind == 'P':
        name, address = text.split(':', 1)
        value = int(address, 16)
        if not validate(None if name == 'ReaProject*' else project, value, name.encode()):
            raise ValueError('invalid ' + name)
    elif kind == 'W':
        value = int(text)
        if not own_window(value):
            raise ValueError('invalid window')
    elif kind == 'K':
        value = api('SectionFromUniqueID', ctypes.c_void_p, ctypes.c_int)(int(text))
        if not value:
            raise ValueError('invalid section')
    elif kind in 'RD':
        at_text, _, name = text.partition(':')
        at = int(at_text)
        if at >= len(slots) or not slots[at]['ptr'] or slots[at]['released'] or (name and slots[at]['type'] != name):
            raise ValueError('invalid earlier result reference')
        value = slots[at]['ptr']
        if kind == 'D':
            slots[at]['released'] = True
    elif kind == 'M':
        value = int(text)
        if not u32.IsMenu(value):
            raise ValueError('invalid menu')
    elif kind == 'N':
        value = u32.CreatePopupMenu()
        if not value:
            raise ValueError('menu not created')
        menus.append((position, value))
    elif kind == 'Z':
        parts = text.split(':')
        guid = bytes.fromhex(parts[1]) if len(parts) > 1 else b''
        value = api('GetRegionOrMarker', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p)(
            project, int(parts[0]), guid
        )
        if not value:
            raise ValueError('invalid region or marker')
    elif kind == 'T':
        value = api('GetIconThemePointer', ctypes.c_void_p, ctypes.c_char_p)(bytes.fromhex(text))
        if not value:
            raise ValueError('no theme entry')
    elif kind == 'E':
        frame, _, data_hex = text.partition(':')
        data = bytes.fromhex(data_hex)
        if not data or len(data) > 65536:
            raise ValueError('bad MIDI event')
        packed = int(frame).to_bytes(4, 'little', signed=True) + len(data).to_bytes(4, 'little') + data.ljust(4, b'\0')
        keep.append(ctypes.create_string_buffer(packed, 8 + max(4, len(data))))
        value = ctypes.addressof(keep[-1])
    elif kind == 'C':
        parts = text.split(':')
        if len(parts) != 3:
            raise ValueError('bad ACCEL')
        packed = (
            bytes([int(parts[0]) & 255, 0])
            + (int(parts[1]) & 0xFFFF).to_bytes(2, 'little')
            + (int(parts[2]) & 0xFFFF).to_bytes(2, 'little')
        )
        keep.append(ctypes.create_string_buffer(packed, 6))
        value = ctypes.addressof(keep[-1])
    elif kind == 'G':
        parts = text.split(':')
        if len(parts) != 4:
            raise ValueError('bad MSG')
        if not own_window(int(parts[0])):
            raise ValueError('invalid window')
        keep.append(
            MSG(
                hwnd=int(parts[0]),
                message=int(parts[1]),
                wParam=int(parts[2]),
                lParam=int(parts[3]),
                time=k32.GetTickCount(),
            )
        )
        value = ctypes.addressof(keep[-1])
    elif kind == 'F':
        ctype_of = COMPARE.get(text[:-1])
        if not ctype_of or text[-1:] not in 'ad':
            raise ValueError('unknown comparator')
        sign = 1 if text[-1] == 'a' else -1
        keep.append(
            COMPARATOR(
                lambda a, b, t=ctype_of, s=sign: s * (
                    (t.from_address(a).value > t.from_address(b).value)
                    - (t.from_address(a).value < t.from_address(b).value)
                )
            )
        )
        value = ctypes.cast(keep[-1], ctypes.c_void_p).value
    elif kind == 'A':
        parts = text.split(':')
        if len(parts) < 2 or len(parts[0]) != 1 or parts[0] not in WIDTH:
            raise ValueError('bad array')
        code, count = parts[0], int(parts[1])
        if count < 1 or count > 65536:
            raise ValueError('bad array size')
        initial = parts[2] if len(parts) > 2 else ''
        if code == 'c':
            data = bytes.fromhex(initial)[:count - 1]
            block = ctypes.create_string_buffer(data, count + 1)
        else:
            block = (CTYPE[code] * count)()
            for at, item in enumerate(initial.split(',')[:count] if initial else []):
                block[at] = float(item) if code in 'df' else int(item)
        keep.append(block)
        arrays.append((position, code, count, block))
        value = ctypes.addressof(block)
    else:
        raise ValueError('bad argument kind')

    return value, ctype


def _format_return(kind, rest, value):
    slot = {'ptr': 0, 'owned': False, 'released': False, 'type': '', 'destroyer': ''}
    if kind == 'v':
        shown = ''
    elif kind in 'df':
        shown = format_number(value, kind)
    elif kind == 'b':
        shown = '1' if (value & 0xFF) else '0'
    elif kind == 'i':
        shown = str(ctypes.c_int32(value & 0xFFFFFFFF).value)
    elif kind == 'u':
        shown = str(value & 0xFFFFFFFF)
    elif kind == 'q':
        shown = str(ctypes.c_int64(value).value)
    elif kind in 'sS':
        if not value:
            shown = 'null'
        elif kind == 's':
            shown = ctypes.string_at(value)[:65536].hex()
        else:
            size = 0
            while size < 65536 and (
                ctypes.c_ubyte.from_address(value + size).value
                or (size > 0 and ctypes.c_ubyte.from_address(value + size - 1).value)
            ):
                size += 1
            shown = ctypes.string_at(value, size).hex()
    elif kind == 'x':
        code = rest[:1]
        if not value:
            shown = 'null'
        elif code == 'g':
            shown = ctypes.string_at(value, 16).hex()
        elif code in 'iqdf':
            shown = format_number(CTYPE[code].from_address(value).value, code)
        elif code == 'b':
            shown = '1' if ctypes.c_ubyte.from_address(value).value else '0'
        elif code == 'c':
            shown = str(ctypes.c_byte.from_address(value).value)
        else:
            shown = '?'
    elif kind == 'h':
        shown = ctypes.string_at(value).hex() if value else 'null'
        slot.update(type='char*', destroyer=rest, ptr=value, owned=bool(value))
    elif kind in 'po':
        name, _, destroyer = rest.partition('|')
        slot.update(type=name, destroyer=destroyer, ptr=value, owned=(kind == 'o' and bool(value)))
        shown = '%x' % value
    else:
        shown = str(value)
    return shown, slot


def ccall(request):
    out = []
    slots = []
    status = 1
    validate = api('ValidatePtr2', ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p)
    project = api('EnumProjects', ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_int)(-1, None, 0)

    for index, line in enumerate(request.split('\n')):
        if not line:
            slots.append({'ptr': 0, 'owned': False, 'released': False, 'type': '', 'destroyer': ''})
            continue
        fields = line.split('\t')
        keep = []
        arrays = []
        menus = []
        try:
            if len(fields) < 2 or len(fields) > 22:
                raise ValueError('bad request line')
            function = getapi(fields[0].encode())
            if not function:
                raise ValueError('function not available: ' + fields[0])
            values = []
            types = []
            for position, argument in enumerate(fields[2:]):
                val, ctype = _decode_argument(argument, position, project, validate, slots, keep, arrays, menus)
                values.append(val)
                types.append(ctype)
            ret_kind = fields[1][:1] or 'v'
            restype = ctypes.c_double if ret_kind == 'd' else ctypes.c_float if ret_kind == 'f' else ctypes.c_uint64
            value = ctypes.CFUNCTYPE(restype, *types)(function)(*values)
        except ValueError as error:
            for _, menu in menus:
                u32.DestroyMenu(menu)
            out.append('%d\terr\t%s' % (index, error))
            status = 0
            break

        shown, slot = _format_return(ret_kind, fields[1][2:], value)
        row = '%d\tok\t%s' % (index, shown)
        for position, code, count, block in arrays:
            if code == 'c':
                text = block.value.hex()
            else:
                text = ','.join(format_number(block[at], code) for at in range(min(count, 4096)))
            row += '\t%d=%s' % (position, text)
        for position, menu in menus:
            row += '\t%d=%s' % (position, read_first_level_menu(menu))
            u32.DestroyMenu(menu)
        out.append(row)
        slots.append(slot)

    released = sum(1 for slot in reversed(slots) if release_slot(slot))
    out.append('released\t%d' % released)
    return '%d\n%s\n' % (status, '\n'.join(out))


def ccall_request(payload):
    popup = None
    if payload.startswith('#menu\t'):
        first, _, payload = payload.partition('\n')
        popup = Popup()
        popup.load(first[6:])
    try:
        return ccall(payload)
    finally:
        if popup:
            if popup.armed:
                popup.armed = False
                if popup.status in (WAITING, NO_MATCH):
                    popup.status = NO_MATCH if popup.menus else EXPIRED
            patched = len(popup.slots)
            popup.unpatch()
            popup.publish(patched)
