"""Raw config variable reader, source peaks, preview playback, and audio device hook.

ASCII-only: REAPER reads Python scripts using the Windows system code page.
"""
import ctypes

from .reaper_api import (
    SOURCE_CHANNELS,
    SOURCE_LENGTH,
    SOURCE_RATE,
    SOURCE_SAMPLES,
    api,
    current_project,
    delete_object,
    ext,
    getapi,
    k32,
    method,
    pump,
    set_ext,
    source_of,
    track_of,
)


def cfg_get(payload):
    """Read raw setting bytes: current project settings first, then global."""
    offset_of = api('projectconfig_var_getoffs', ctypes.c_int, ctypes.c_char_p, ctypes.POINTER(ctypes.c_int))
    project_address = api('projectconfig_var_addr', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)
    global_address = api('get_config_var', ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(ctypes.c_int))
    out = []
    for name in payload.split('\t'):
        if not name or len(name) > 64 or not all(c.isascii() and (c.isalnum() or c == '_') for c in name):
            raise ValueError('bad setting name')
        size = ctypes.c_int(0)
        offset = offset_of(name.encode(), ctypes.byref(size))
        scope, address = 'project', project_address(None, offset) if offset > 0 else None
        if not address:
            size = ctypes.c_int(0)
            scope, address = 'global', global_address(name.encode(), ctypes.byref(size))
        if not address or size.value <= 0 or size.value > 4096:
            out.append('none\t')
        else:
            out.append(scope + '\t' + ctypes.string_at(address, size.value).hex())
    return '\n'.join(out)


class PeakTransfer(ctypes.Structure):
    _fields_ = [
        ('start_time', ctypes.c_double),
        ('peakrate', ctypes.c_double),
        ('numpeak_points', ctypes.c_int),
        ('nchpeaks', ctypes.c_int),
        ('peaks', ctypes.c_void_p),
        ('peaks_out', ctypes.c_int),
        ('output_mode', ctypes.c_int),
        ('absolute_time_s', ctypes.c_double),
        ('peaks_minvals', ctypes.c_void_p),
        ('peaks_minvals_used', ctypes.c_int),
        ('samplerate', ctypes.c_double),
        ('exp', ctypes.c_void_p * 30),
    ]


class SourceTransfer(ctypes.Structure):
    _fields_ = [
        ('time_s', ctypes.c_double),
        ('samplerate', ctypes.c_double),
        ('nch', ctypes.c_int),
        ('length', ctypes.c_int),
        ('samples', ctypes.c_void_p),
        ('samples_out', ctypes.c_int),
        ('midi_events', ctypes.c_void_p),
        ('approximate_playback_latency', ctypes.c_double),
        ('absolute_time_s', ctypes.c_double),
        ('force_bpm', ctypes.c_double),
    ]


def peaks_request(payload):
    fields = payload.split('\t')
    if len(fields) < 6:
        return '0\n'
    name = fields[0]
    start, rate = float(fields[2]), float(fields[3])
    points, channels = int(fields[4]), int(fields[5])
    if rate <= 0 or rate > 100000 or points < 1 or points > 65536 or channels < 1 or channels > 8:
        return '0\n'
    source = source_of(current_project(), 'take', fields[1])
    if not source:
        return '-1\n'
    try:
        peaks = (ctypes.c_double * (points * channels))()
        minimum = (ctypes.c_double * (points * channels))()
        source_rate = method(source, SOURCE_RATE, ctypes.c_double)(source)
        transfer = PeakTransfer(
            start_time=start,
            peakrate=rate,
            numpeak_points=points,
            nchpeaks=channels,
            peaks=ctypes.addressof(peaks),
            peaks_minvals=ctypes.addressof(minimum),
            samplerate=source_rate,
        )
        out = ''
        result = 0
        if name in ('HiresPeaksFromSource', 'GetPeaksBitmap'):
            api('HiresPeaksFromSource', None, ctypes.c_void_p, ctypes.c_void_p)(source, ctypes.byref(transfer))
            if name == 'GetPeaksBitmap':
                width = int(fields[6]) if len(fields) > 6 else 0
                height = int(fields[7]) if len(fields) > 7 else 0
                amplitude = float(fields[8]) if len(fields) > 8 else 1.0
                if width < 1 or width > 4096 or height < 1 or height > 4096:
                    return '0\n'
                bitmap = api('LICE_CreateBitmap', ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int)(
                    0, width, height
                )
                drawn = api(
                    'GetPeaksBitmap', ctypes.c_void_p, ctypes.c_void_p, ctypes.c_double, ctypes.c_int, ctypes.c_int, ctypes.c_void_p
                )(ctypes.byref(transfer), amplitude, width, height, bitmap)
                bits = api('LICE__GetBits', ctypes.c_void_p, ctypes.c_void_p)(bitmap)
                span = api('LICE__GetRowSpan', ctypes.c_int, ctypes.c_void_p)(bitmap)
                lit = 0
                if bits:
                    for y in range(height):
                        row = (ctypes.c_uint32 * width).from_address(bits + y * span * 4)
                        lit += sum(1 for pixel in row if pixel & 0xFFFFFF)
                kind_label = 'null' if not drawn else 'same' if drawn == bitmap else 'other'
                out += 'bitmap\t%d\t%d\t%d\t%s\n' % (width, height, lit, kind_label)
                api('LICE__Destroy', None, ctypes.c_void_p)(bitmap)
        elif name in ('CalculatePeaks', 'CalculatePeaksFloatSrcPtr'):
            length = int(points * (source_rate / rate) + 0.5) if source_rate > 0 else 0
            if length < 1 or length > 4 * 1024 * 1024 // channels:
                return '0\n'
            samples = (ctypes.c_double * (length * channels))()
            block = SourceTransfer(
                time_s=start,
                samplerate=source_rate,
                nch=channels,
                length=length,
                samples=ctypes.addressof(samples),
                absolute_time_s=start,
            )
            method(source, SOURCE_SAMPLES, None, ctypes.c_void_p)(source, ctypes.byref(block))
            if name == 'CalculatePeaksFloatSrcPtr':
                floats = (ctypes.c_float * (length * channels))(*samples)
                block.samples = ctypes.addressof(floats)
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(ctypes.byref(block), ctypes.byref(transfer))
            out += 'samples\t%d\t%.17g\n' % (block.samples_out, source_rate)
        else:
            return '0\n'

        out += 'result\t%d\t%d\t%d\n' % (result, transfer.peaks_out, transfer.peaks_minvals_used)
        count = min(transfer.peaks_out, points)
        for ch in range(channels):
            max_vals = ','.join('%.6g' % peaks[i * channels + ch] for i in range(count))
            min_vals = ','.join('%.6g' % minimum[i * channels + ch] for i in range(count))
            out += 'max%d\t%s\nmin%d\t%s\n' % (ch, max_vals, ch, min_vals)
        return '1\n' + out
    finally:
        delete_object(source)


class PreviewRegister(ctypes.Structure):
    _fields_ = [
        ('cs', ctypes.c_byte * 40),
        ('src', ctypes.c_void_p),
        ('m_out_chan', ctypes.c_int),
        ('curpos', ctypes.c_double),
        ('loop', ctypes.c_bool),
        ('volume', ctypes.c_double),
        ('peakvol', ctypes.c_double * 2),
        ('preview_track', ctypes.c_void_p),
    ]


def previews_load():
    """Previews live in process memory between calls: id, address, play_kind, project."""
    return [[int(v) for v in line.split('\t')] for line in ext('previews').split('\n') if line]


def previews_save(rows):
    set_ext('previews', '\n'.join('\t'.join(str(v) for v in row) for row in rows))


def preview_stop(row):
    register = ctypes.c_void_p(row[1])
    if row[2] == 1:
        api('StopPreview', ctypes.c_int, ctypes.c_void_p)(register)
    elif row[2] == 2:
        api('StopTrackPreview', ctypes.c_int, ctypes.c_void_p)(register)
    elif row[2] == 3:
        api('StopTrackPreview2', ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(row[3], register)
    row[2] = 0


def preview_request(payload):
    fields = payload.split('\t')
    op = fields[0]
    rows = previews_load()
    project = current_project()
    find = lambda text: next((row for row in rows if text.isdigit() and row[0] == int(text)), None)

    if op == 'create':
        if len(fields) < 7 or len(rows) >= 16:
            return '0\n'
        source = source_of(project, fields[1], fields[2])
        if not source:
            return '-1\n'
        track = None
        if fields[6]:
            track = track_of(project, fields[6])
            if not track:
                delete_object(source)
                return '-1\n'
        address = k32.HeapAlloc(k32.GetProcessHeap(), 8, ctypes.sizeof(PreviewRegister))
        k32.InitializeCriticalSection(address)
        register = PreviewRegister.from_address(address)
        register.src = source
        register.volume = float(fields[3])
        register.loop = fields[4] == '1'
        register.m_out_chan = int(fields[5])
        register.curpos = 0
        if track:
            register.preview_track = track
            register.m_out_chan = -1
        number_id = int(ext('preview_next') or '0') + 1
        set_ext('preview_next', str(number_id))
        rows.append([number_id, address, 0, project or 0])
        previews_save(rows)
        length = method(source, SOURCE_LENGTH, ctypes.c_double)(source)
        channels = method(source, SOURCE_CHANNELS, ctypes.c_int)(source)
        return '1\n%d\t%.17g\t%d' % (number_id, length, channels)

    if op == 'call':
        row = find(fields[1]) if len(fields) > 2 else None
        if not row or not getapi(fields[2].encode()):
            return '-1\n'
        name = fields[2]
        register = ctypes.c_void_p(row[1])
        arg_float = lambda idx: float(fields[idx]) if idx < len(fields) else 0.0
        result = 0
        if name in ('PlayPreview', 'PlayTrackPreview'):
            if row[2]:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p)(register)
            if result:
                row[2] = 1 if name == 'PlayPreview' else 2
        elif name == 'PlayPreviewEx':
            if row[2]:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_int, ctypes.c_double)(
                register, int(arg_float(3)), arg_float(4)
            )
            if result:
                row[2] = 1
        elif name == 'PlayTrackPreview2':
            if row[2]:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(project, register)
            if result:
                row[2], row[3] = 3, project
        elif name == 'PlayTrackPreview2Ex':
            if row[2]:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_double)(
                project, register, int(arg_float(3)), arg_float(4)
            )
            if result:
                row[2], row[3] = 3, project
        elif name in ('StopPreview', 'StopTrackPreview'):
            if row[2] != (1 if name == 'StopPreview' else 2):
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p)(register)
            row[2] = 0
        elif name == 'StopTrackPreview2':
            if row[2] != 3:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p)(row[3], register)
            row[2] = 0
        elif name == 'StartPreviewFade':
            if not row[2]:
                return '0\n'
            result = api(name, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_double, ctypes.c_int)(
                row[3], register, arg_float(3), int(arg_float(4))
            )
        else:
            return '0\n'
        previews_save(rows)
        return '1\n%d\t%d' % (result, row[2])

    if op in ('status', 'set'):
        row = find(fields[1]) if len(fields) > 1 else None
        if not row:
            return '-1\n'
        register = PreviewRegister.from_address(row[1])
        k32.EnterCriticalSection(row[1])
        try:
            if op == 'set' and len(fields) > 3:
                if fields[2] == 'volume':
                    register.volume = float(fields[3])
                elif fields[2] == 'curpos':
                    register.curpos = float(fields[3])
                elif fields[2] == 'loop':
                    register.loop = fields[3] == '1'
            out = '%d\t%.17g\t%.17g\t%d\t%.9g\t%.9g\t%d' % (
                row[2],
                register.curpos,
                register.volume,
                1 if register.loop else 0,
                register.peakvol[0],
                register.peakvol[1],
                register.m_out_chan,
            )
        finally:
            k32.LeaveCriticalSection(row[1])
        return '1\n' + out

    if op == 'destroy':
        row = find(fields[1]) if len(fields) > 1 else None
        if not row:
            return '-1\n'
        preview_stop(row)
        source = PreviewRegister.from_address(row[1]).src
        k32.DeleteCriticalSection(row[1])
        delete_object(source)
        k32.HeapFree(k32.GetProcessHeap(), 0, row[1])
        rows.remove(row)
        previews_save(rows)
        return '1\ndestroyed'

    if op == 'list':
        return '1\n' + ''.join('%d\t%d\n' % (row[0], row[2]) for row in rows) + 'count\t%d' % len(rows)

    return '0\n'


class AudioHook(ctypes.Structure):
    pass


AUDIO_CALLBACK = ctypes.CFUNCTYPE(None, ctypes.c_bool, ctypes.c_int, ctypes.c_double, ctypes.POINTER(AudioHook))
AudioHook._fields_ = [
    ('OnAudioBuffer', AUDIO_CALLBACK),
    ('userdata1', ctypes.c_void_p),
    ('userdata2', ctypes.c_void_p),
    ('input_nch', ctypes.c_int),
    ('output_nch', ctypes.c_int),
    ('GetBuffer', ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_bool, ctypes.c_int)),
]


def audio_request(payload):
    """Register Audio_RegHardwareHook, measure post-FX channel peaks, then unregister."""
    fields = payload.split('\t')
    if fields[0] != 'measure' or len(fields) < 3:
        return '0\n'
    limit = int(fields[1])
    wait = min(5000, max(50, int(fields[2])))
    if limit < 1 or limit > 100000:
        return '0\n'

    state = {'blocks': 0, 'rate': 0.0, 'out': [0.0] * 64, 'in': [0.0] * 64}

    def on_audio(is_post, length, rate, hook_ptr):
        try:
            if not is_post or state['blocks'] >= limit or length <= 0:
                return
            for side, count in (('in', hook_ptr.contents.input_nch), ('out', hook_ptr.contents.output_nch)):
                for ch in range(min(count, 64)):
                    data = hook_ptr.contents.GetBuffer(side == 'out', ch)
                    if data:
                        samples = (ctypes.c_double * length).from_address(data)
                        state[side][ch] = max(state[side][ch], max(samples), -min(samples))
            state['blocks'] += 1
            state['rate'] = rate
        except Exception:
            pass

    hook = AudioHook(OnAudioBuffer=AUDIO_CALLBACK(on_audio))
    register = api('Audio_RegHardwareHook', ctypes.c_int, ctypes.c_bool, ctypes.c_void_p)
    result = register(True, ctypes.byref(hook))
    if result <= 0:
        return '0\nstarted\t%d' % result
    try:
        pump(wait / 1000)
    finally:
        register(False, ctypes.byref(hook))
        pump(0.05)

    out_peaks = ','.join('%.6g' % v for v in state['out'][:min(64, max(0, hook.output_nch))])
    in_peaks = ','.join('%.6g' % v for v in state['in'][:min(64, max(0, hook.input_nch))])
    return '1\n0\t%d\t%.17g\t%d\t%d\nout\t%s\nin\t%s' % (
        state['blocks'], state['rate'], hook.input_nch, hook.output_nch, out_peaks, in_peaks
    )
