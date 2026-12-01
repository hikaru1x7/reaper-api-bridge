import sys
SLOT = 'c'
with open(sys.path[0] + '/native-bridge.py', 'r', encoding='ascii') as _f:
    _code = _f.read()
exec(compile(_code, 'native-bridge.py', 'exec'))
