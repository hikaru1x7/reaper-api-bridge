"""REAPER local OSC transaction bridge without network sockets.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes

from .reaper_api import api, pump


def osc_pad(data):
    return data + b'\0' * (4 - len(data) % 4)


def osc_decode(message):
    end = message.find(b'\0')
    end = len(message) if end < 0 else end
    out = message[:end].decode('utf-8', 'replace')
    at = (end + 4) & ~3
    if at >= len(message) or message[at:at + 1] != b',':
        return out + '\t'
    stop = message.find(b'\0', at)
    stop = len(message) if stop < 0 else stop
    tags = message[at + 1:stop].decode('latin1')
    out += '\t' + tags
    at = (stop + 4) & ~3
    for tag in tags:
        if tag in 'if' and at + 4 <= len(message):
            raw = message[at:at + 4]
            at += 4
            if tag == 'i':
                out += '\t' + str(int.from_bytes(raw, 'big', signed=True))
            else:
                out += '\t' + ('%.9g' % ctypes.c_float.from_buffer_copy(raw[::-1]).value)
        elif tag == 's' and at < len(message):
            stop = message.find(b'\0', at)
            stop = len(message) if stop < 0 else stop
            out += '\t' + message[at:stop].hex()
            at = (stop + 4) & ~3
        else:
            break
    return out


def osc_request(payload):
    """One local OSC round-trip: open handler, optional send, pump messages, close."""
    fields = payload.split('\t')
    refresh = fields[0] == '1'
    wait = min(3000, max(0, int(fields[1])))
    send = fields[2:]
    packet = None

    if send:
        address, tags, values = send[0], send[1], send[2:]
        if not address.startswith('/') or len(tags) != len(values):
            raise ValueError('bad OSC message')
        packet = osc_pad(address.encode()) + osc_pad((',' + tags).encode())
        for tag, value in zip(tags, values):
            if tag == 'i':
                packet += (int(value) & 0xFFFFFFFF).to_bytes(4, 'big')
            elif tag == 'f':
                packet += bytes(ctypes.c_float(float(value)))[::-1]
            elif tag == 's':
                packet += osc_pad(bytes.fromhex(value))
            else:
                raise ValueError('bad OSC type')
        if len(packet) >= 1024:
            raise ValueError('OSC message too long')

    received = []
    callback_type = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)

    def on_message(target, message, size):
        if message and size > 0:
            received.append(ctypes.string_at(message, size))
            del received[:-5000]
        return True

    callback = callback_type(on_message)
    handler = api('CreateLocalOscHandler', ctypes.c_void_p, ctypes.c_void_p, callback_type)(None, callback)
    if not handler:
        raise RuntimeError('CreateLocalOscHandler failed')

    register = api('plugin_register', ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p)
    count = api('GetProjectStateChangeCount', ctypes.c_int, ctypes.c_void_p)
    register(b'csurf_inst', handler)
    after_send = ''
    try:
        if refresh:
            api('TrackList_UpdateAllExternalSurfaces', None)()
        if packet:
            pump(0.15)
            del received[:]
            api('SendLocalOscMessage', None, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int)(
                handler, packet, len(packet)
            )
            after_send = str(count(None))
        pump(wait / 1000)
    finally:
        register(b'-csurf_inst', handler)
        api('DestroyLocalOscHandler', None, ctypes.c_void_p)(handler)
    return after_send + '\n' + ''.join(osc_decode(msg) + '\n' for msg in received) + 'left\t0'
