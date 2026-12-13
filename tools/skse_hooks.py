"""Verified compile-time hook injector for the built-in clean-room SKSE runtime."""
from pathlib import Path
import re
import struct

REQUIRED_HOOKS = frozenset({
    'register_papyrus',
    'scaleform_load_movie',
    'scaleform_translator',
    'papyrus_error',
    'ui_message',
})


def _pe_sections(exe_path):
    data = Path(exe_path).read_bytes()
    if len(data) < 64 or data[:2] != b'MZ':
        raise ValueError('expected a 32-bit Windows executable')
    pe = struct.unpack_from('<I', data, 0x3C)[0]
    if pe < 64 or pe + 24 > len(data) or data[pe:pe+4] != b'PE\0\0':
        raise ValueError('invalid PE header')
    machine = struct.unpack_from('<H', data, pe + 4)[0]
    count = struct.unpack_from('<H', data, pe + 6)[0]
    optional = struct.unpack_from('<H', data, pe + 20)[0]
    sec_off = pe + 24 + optional
    if not count or optional < 32 or sec_off + 40 * count > len(data):
        raise ValueError('invalid PE section table')
    if machine != 0x14c or struct.unpack_from('<H', data, pe + 24)[0] != 0x10b:
        raise ValueError('expected a 32-bit x86 PE image')
    base = struct.unpack_from('<I', data, pe + 24 + 28)[0]
    sections = []
    has_bind = False
    for i in range(count):
        offset = sec_off + 40 * i
        if data[offset:offset+8].rstrip(b'\0') == b'.bind':
            has_bind = True
        vsize, rva, rsize, raw = struct.unpack_from('<IIII', data, offset + 8)
        if rsize and raw + rsize > len(data):
            raise ValueError('truncated PE section')
        sections.append((base + rva, min(vsize, rsize) if vsize else rsize, raw))
    return data, sections, has_bind


def _va_offset(sections, va, length=1):
    for start, span, raw in sections:
        if start <= va and va + length <= start + span:
            return raw + (va - start)
    return None


def verify_exe(exe_path):
    """Confirm the expected x86 hook sites and singletons in TESV.exe 1.9.32.0.8."""
    data, sections, has_bind = _pe_sections(exe_path)
    hint = (' (the image contains .bind and is unsuitable as a direct build input)'
            if has_bind else '')
    call_sites = [
        (0x008F99E7, 0x008F0630, 'register_papyrus'),
        (0x00A60F16, 0x00926020, 'scaleform_load_movie'),
        (0x00A61341, 0x00A64F50, 'scaleform_translator'),
    ]
    for site, callee, name in call_sites:
        pos = _va_offset(sections, site, 5)
        if pos is None or data[pos] != 0xE8:
            raise ValueError(f'SKSE hook {name}: missing complete x86 CALL at {site:#x}{hint}')
        rel = struct.unpack_from('<i', data, pos + 1)[0]
        if site + 5 + rel != callee:
            raise ValueError(f'SKSE hook {name}: CALL target mismatch at {site:#x}{hint}')
    ui_pos = _va_offset(sections, 0x00431B00)
    if ui_pos is None:
        raise ValueError('SKSE hook ui_message: entry 0x00431b00 outside executable sections')
    err_pos = _va_offset(sections, 0x00C398A0)
    if err_pos is None:
        raise ValueError('SKSE hook papyrus_error: entry 0x00c398a0 outside executable sections')


def instrument(content, enabled=True):
    """Inject SKSE host hooks into a translated C translation unit.

    Returns `(modified_bytes, matched_hook_names)`.
    """
    if not enabled:
        return content, set()

    matched = set()
    decls = []

    # Hook 1: end of SkyrimVM::RegisterAllFunctions (after CALL 0x008f0630)
    papyrus_re = re.compile(
        rb'(L_8f99e7:.*?SAVE_REGS;)(g_8f0630\(c\);)(LOAD_REGS;)',
        re.DOTALL,
    )
    if b'L_8f99e7:' in content:
        content, n = papyrus_re.subn(
            rb'\1\2skse_hook_register_papyrus(c);\3',
            content,
            count=1,
        )
        if n != 1:
            raise ValueError('SKSE hook register_papyrus: pattern mismatch at L_8f99e7')
        matched.add('register_papyrus')
        decls.append(b'void skse_hook_register_papyrus(CPU *);')

    # Hook 2: BSScaleformManager::LoadMovie right before _root.InitExtensions (CALL 0x00926020)
    scaleform_re = re.compile(
        rb'(L_a60f16:.*?SAVE_REGS;)(g_926020\(c\);)',
        re.DOTALL,
    )
    if b'L_a60f16:' in content:
        content, n = scaleform_re.subn(
            rb'\1skse_hook_scaleform_load_movie(c);\2',
            content,
            count=1,
        )
        if n != 1:
            raise ValueError('SKSE hook scaleform_load_movie: pattern mismatch at L_a60f16')
        matched.add('scaleform_load_movie')
        decls.append(b'void skse_hook_scaleform_load_movie(CPU *);')

    # Hook 2b: BSScaleformLoader translator init (right after vanilla ParseTranslation g_a64f50)
    trans_re = re.compile(
        rb'(L_a61341:.*?SAVE_REGS;)(g_a64f50\(c\);)(LOAD_REGS;)',
        re.DOTALL,
    )
    if b'L_a61341:' in content:
        content, n = trans_re.subn(
            rb'\1\2skse_hook_scaleform_translator(c);\3',
            content,
            count=1,
        )
        if n != 1:
            raise ValueError('SKSE hook scaleform_translator: pattern mismatch at L_a61341')
        matched.add('scaleform_translator')
        decls.append(b'void skse_hook_scaleform_translator(CPU *);')

    # Hook 3: UIMessageQueue::AddMessage entry (right after RT_ENTER, before LOAD_ENTRY)
    ui_re = re.compile(rb'(RT_ENTER\(0x431b00u\);)(LOAD_ENTRY;)')
    if b'RT_ENTER(0x431b00u);' in content:
        content, n = ui_re.subn(
            rb'\1skse_hook_ui_message(c);\2',
            content,
            count=1,
        )
        if n != 1:
            raise ValueError('SKSE hook ui_message: pattern mismatch at 0x431b00')
        matched.add('ui_message')
        decls.append(b'void skse_hook_ui_message(CPU *);')

    # Hook 4: Papyrus VM ErrorLogger::PostError entry (0x00c398a0)
    err_re = re.compile(rb'(RT_ENTER\(0xc398a0u\);)(LOAD_ENTRY;)')
    if b'RT_ENTER(0xc398a0u);' in content:
        content, n = err_re.subn(
            rb'\1skse_hook_papyrus_error(c);\2',
            content,
            count=1,
        )
        if n != 1:
            raise ValueError('SKSE hook papyrus_error: pattern mismatch at 0xc398a0')
        matched.add('papyrus_error')
        decls.append(b'void skse_hook_papyrus_error(CPU *);')

    if decls:
        header_block = b'#include "rt.h"\n' + b'\n'.join(decls)
        if b'#include "rt.h"' not in content:
            raise ValueError('SKSE hook injector: missing #include "rt.h" anchor')
        content = content.replace(b'#include "rt.h"', header_block, 1)

    return content, matched
