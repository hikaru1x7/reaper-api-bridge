"""Low-level Win32 bindings, REAPER plugin_getapi resolver, and shared helpers.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes
import time
from ctypes import wintypes as W

NS = b'reaper_control_native'

k32 = ctypes.WinDLL('kernel32')
u32 = ctypes.WinDLL('user32')
psapi = ctypes.WinDLL('psapi')

# Kernel32 prototypes
k32.GetModuleHandleW.restype = ctypes.c_void_p
k32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
k32.GetModuleHandleA.restype = ctypes.c_void_p
k32.GetModuleHandleA.argtypes = [ctypes.c_char_p]
k32.GetModuleHandleExA.argtypes = [W.DWORD, ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
k32.GetModuleFileNameA.argtypes = [ctypes.c_void_p, ctypes.c_char_p, W.DWORD]
k32.GetProcAddress.restype = ctypes.c_void_p
k32.GetProcAddress.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
k32.VirtualProtect.restype = W.BOOL
k32.VirtualProtect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, W.DWORD, ctypes.POINTER(W.DWORD)]
k32.GetCurrentProcess.restype = ctypes.c_void_p
k32.GetProcessHeap.restype = ctypes.c_void_p
k32.HeapAlloc.restype = ctypes.c_void_p
k32.HeapAlloc.argtypes = [ctypes.c_void_p, W.DWORD, ctypes.c_size_t]
k32.HeapFree.argtypes = [ctypes.c_void_p, W.DWORD, ctypes.c_void_p]
k32.GetPrivateProfileIntA.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p]
for _cs_fn in ('InitializeCriticalSection', 'DeleteCriticalSection', 'EnterCriticalSection', 'LeaveCriticalSection'):
    getattr(k32, _cs_fn).argtypes = [ctypes.c_void_p]
    getattr(k32, _cs_fn).restype = None

# Psapi prototypes
psapi.EnumProcessModules.restype = W.BOOL
psapi.EnumProcessModules.argtypes = [ctypes.c_void_p, ctypes.c_void_p, W.DWORD, ctypes.POINTER(W.DWORD)]

# User32 structures and prototypes
class MENUITEMINFOW(ctypes.Structure):
    _fields_ = [
        ('cbSize', W.UINT),
        ('fMask', W.UINT),
        ('fType', W.UINT),
        ('fState', W.UINT),
        ('wID', W.UINT),
        ('hSubMenu', ctypes.c_void_p),
        ('hbmpChecked', ctypes.c_void_p),
        ('hbmpUnchecked', ctypes.c_void_p),
        ('dwItemData', ctypes.c_size_t),
        ('dwTypeData', ctypes.c_void_p),
        ('cch', W.UINT),
        ('hbmpItem', ctypes.c_void_p),
    ]


class MENUITEMINFOA(ctypes.Structure):
    _fields_ = MENUITEMINFOW._fields_


class MSG(ctypes.Structure):
    _fields_ = [
        ('hwnd', ctypes.c_void_p),
        ('message', W.UINT),
        ('wParam', ctypes.c_size_t),
        ('lParam', ctypes.c_ssize_t),
        ('time', W.DWORD),
        ('pt', W.POINT),
        ('lPrivate', W.DWORD),
    ]


u32.PostMessageW.argtypes = [ctypes.c_void_p, W.UINT, ctypes.c_size_t, ctypes.c_ssize_t]
u32.GetMenuItemCount.argtypes = [ctypes.c_void_p]
u32.GetMenuItemInfoW.argtypes = [ctypes.c_void_p, W.UINT, W.BOOL, ctypes.POINTER(MENUITEMINFOW)]
u32.GetMenuItemInfoA.argtypes = [ctypes.c_void_p, W.UINT, W.BOOL, ctypes.POINTER(MENUITEMINFOA)]
u32.PeekMessageW.argtypes = [ctypes.POINTER(MSG), ctypes.c_void_p, W.UINT, W.UINT, W.UINT]
u32.DispatchMessageW.argtypes = [ctypes.POINTER(MSG)]
u32.TranslateMessage.argtypes = [ctypes.POINTER(MSG)]
u32.MsgWaitForMultipleObjects.argtypes = [W.DWORD, ctypes.c_void_p, W.BOOL, W.DWORD, W.DWORD]
u32.IsWindow.argtypes = [ctypes.c_void_p]
u32.IsMenu.argtypes = [ctypes.c_void_p]
u32.GetWindowThreadProcessId.argtypes = [ctypes.c_void_p, ctypes.POINTER(W.DWORD)]
u32.CreatePopupMenu.restype = ctypes.c_void_p
u32.DestroyMenu.argtypes = [ctypes.c_void_p]
u32.GetSubMenu.restype = ctypes.c_void_p
u32.GetSubMenu.argtypes = [ctypes.c_void_p, ctypes.c_int]
u32.LoadMenuW.restype = ctypes.c_void_p
u32.LoadMenuW.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
u32.GetMenuStringW.argtypes = [ctypes.c_void_p, W.UINT, ctypes.c_wchar_p, ctypes.c_int, W.UINT]
u32.GetWindow.restype = ctypes.c_void_p
u32.GetWindow.argtypes = [ctypes.c_void_p, W.UINT]
u32.GetWindowTextW.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p, ctypes.c_int]
u32.GetDlgCtrlID.argtypes = [ctypes.c_void_p]
u32.IsWindowVisible.argtypes = [ctypes.c_void_p]
u32.DestroyWindow.argtypes = [ctypes.c_void_p]
u32.CreateWindowExW.restype = ctypes.c_void_p
u32.CreateWindowExW.argtypes = [
    W.DWORD, ctypes.c_wchar_p, ctypes.c_wchar_p, W.DWORD,
    ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
    ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
]
u32.CreateDialogParamW.restype = ctypes.c_void_p
u32.CreateDialogParamW.argtypes = [
    ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_ssize_t,
]

# PCM_source virtual table slots (Microsoft x64 layout)
SOURCE_DUPLICATE = 1
SOURCE_CHANNELS = 9
SOURCE_RATE = 10
SOURCE_LENGTH = 11
SOURCE_SAMPLES = 16


def u16(address):
    return ctypes.c_uint16.from_address(address).value


def u32at(address):
    return ctypes.c_uint32.from_address(address).value


def u64(address):
    return ctypes.c_uint64.from_address(address).value


def pe_header(base):
    if u16(base) != 0x5A4D:
        return None
    header = base + u32at(base + 0x3C)
    return header if u32at(header) == 0x4550 else None


def find_getapi():
    """Locate plugin_getapi from REAPER's host API table in process memory."""
    base = k32.GetModuleHandleW(None)
    header = pe_header(base)
    table = header + 24 + u16(header + 20)
    parts = {}
    for index in range(u16(header + 6)):
        entry = table + index * 40
        name = ctypes.string_at(entry, 8).rstrip(b'\0')
        if name in (b'.text', b'.rdata', b'.data') and name not in parts:
            parts[name] = (base + u32at(entry + 12), u32at(entry + 8))

    text_start, text_size = parts[b'.text']
    names_start, names_size = parts[b'.rdata']
    data_start, data_size = parts[b'.data']
    names = ctypes.string_at(names_start, names_size)
    data = ctypes.string_at(data_start, data_size)

    found = set()
    at = names.find(b'\0plugin_getapi\0')
    while at >= 0:
        pointer = (names_start + at + 1).to_bytes(8, 'little')
        hit = data.find(pointer)
        while hit >= 0:
            if hit % 8 == 0 and hit + 0x28 <= len(data):
                value = int.from_bytes(data[hit + 0x20:hit + 0x28], 'little')
                if text_start <= value < text_start + text_size:
                    found.add(value)
            hit = data.find(pointer, hit + 1)
        at = names.find(b'\0plugin_getapi\0', at + 1)

    if len(found) != 1:
        raise RuntimeError('plugin_getapi not found in this REAPER build')

    getapi_fn = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p)(found.pop())
    if getapi_fn(b'plugin_getapi') != ctypes.cast(getapi_fn, ctypes.c_void_p).value:
        raise RuntimeError('plugin_getapi check failed')
    return getapi_fn


getapi = find_getapi()


def api(name, restype, *argtypes):
    address = getapi(name.encode())
    if not address:
        raise RuntimeError('REAPER function not available: ' + name)
    return ctypes.CFUNCTYPE(restype, *argtypes)(address)


GetExtState = api('GetExtState', ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p)
SetExtState = api('SetExtState', None, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_bool)
DeleteExtState = api('DeleteExtState', None, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_bool)


def ext(key):
    value = GetExtState(NS, key.encode())
    return value.decode('utf-8', 'replace') if value else ''


def set_ext(key, value):
    SetExtState(NS, key.encode(), value.encode('utf-8'), False)


def own_window(handle):
    owner = W.DWORD()
    return (
        bool(u32.IsWindow(handle))
        and bool(u32.GetWindowThreadProcessId(handle, ctypes.byref(owner)))
        and owner.value == k32.GetCurrentProcessId()
    )


def virtual_call(obj, slot, *args):
    """Call a C++ virtual function of a REAPER object by table slot (Microsoft ABI)."""
    table = u64(obj)
    fn_type = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, *([ctypes.c_uint64] * len(args)))
    return fn_type(u64(table + slot * 8))(obj, *args)


def method(obj, slot, restype, *argtypes):
    return ctypes.CFUNCTYPE(restype, ctypes.c_void_p, *argtypes)(u64(u64(obj) + slot * 8))


def delete_object(obj):
    if obj:
        method(obj, 0, ctypes.c_void_p, ctypes.c_uint)(obj, 1)


def current_project():
    return api('EnumProjects', ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_int)(-1, None, 0)


def guid_of(text):
    guid = (ctypes.c_ubyte * 16)()
    api('stringToGuid', None, ctypes.c_char_p, ctypes.c_void_p)(text.encode(), guid)
    return guid


def source_of(project, kind, value):
    """Return a newly owned PCM_source (caller must delete_object)."""
    if kind == 'file':
        return api('PCM_Source_CreateFromFile', ctypes.c_void_p, ctypes.c_char_p)(bytes.fromhex(value))
    if kind != 'take':
        return None
    take = api('GetMediaItemTakeByGUID', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(project, guid_of(value))
    if not take:
        return None
    source = api('GetSetMediaItemTakeInfo', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p)(
        take, b'P_SOURCE', None
    )
    return method(source, SOURCE_DUPLICATE, ctypes.c_void_p)(source) if source else None


def track_of(project, text):
    wanted = bytes(guid_of(text))
    info = api('GetSetMediaTrackInfo', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p)
    get_track = api('GetTrack', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)
    get_master = api('GetMasterTrack', ctypes.c_void_p, ctypes.c_void_p)
    track_count = api('CountTracks', ctypes.c_int, ctypes.c_void_p)(project)
    for index in range(-1, track_count):
        track = get_master(project) if index < 0 else get_track(project, index)
        guid = info(track, b'GUID', None) if track else None
        if guid and ctypes.string_at(guid, 16) == wanted:
            return track
    return None


def pump(seconds):
    """Pump Win32 messages on the main thread for up to `seconds`."""
    message = MSG()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        while u32.PeekMessageW(ctypes.byref(message), None, 0, 0, 1):
            if message.message == 0x12:
                u32.PostQuitMessage(int(message.wParam))
                return
            u32.TranslateMessage(ctypes.byref(message))
            u32.DispatchMessageW(ctypes.byref(message))
        u32.MsgWaitForMultipleObjects(0, None, False, 15, 0x04FF)
