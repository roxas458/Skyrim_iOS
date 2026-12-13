import argparse,subprocess,tempfile,sys
from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES
from pathlib import Path
root=Path(__file__).resolve().parents[1]
p=argparse.ArgumentParser();p.add_argument('--reference',action='store_true');args=p.parse_args()
with tempfile.TemporaryDirectory() as temp:
    temp=Path(temp);binary=temp/'virtual-test';flags=[]
    if args.reference:
        flags.append('-DFNV_KERNEL_SOURCE_REFERENCE')
        for name,macro in [('gheap','FNV_GHEAP_SOURCE'),('shims_kernel32','FNV_KERNEL_SOURCE')]:
            file=temp/(name+'.c');file.write_bytes(subprocess.check_output(['git','show','5576821:upstream/recomp/host/'+name+'.c'],cwd=root));flags+=['-D'+macro+'="'+str(file)+'"']
    strip = '-Wl,-dead_strip' if sys.platform == 'darwin' else '-Wl,--gc-sections'
    subprocess.run([*COMPILER,*PLATFORM_FLAGS,'-O1','-ffunction-sections','-fdata-sections','-I',str(root/'macos'),'-I',str(root/'upstream/recomp/host'),'-I',str(root/'upstream/recomp'),
        *flags,str(root/'tests/virtual_alloc_test.c'),strip,*LIBRARIES,'-o',str(binary)],check=True)
    failures=[]
    modes = ['occupied','future-heap','future-pages','unreserved-commit','partial-commit','rounding','valid-commit','overflow','zero','spanning-future','spanning-occupied','adjacent']
    if not args.reference:
        modes += ['heap-overflow','realloc-failure','zero-grow','huge-reuse','no-space','reserved-exhaustion',
                  'decommit','module-path']
    for mode in modes:
        result=subprocess.run([str(binary),mode],timeout=15)
        if result.returncode:failures.append(mode)
    if args.reference:
        assert {'occupied','future-heap','future-pages','unreserved-commit','partial-commit','rounding','overflow','zero'}<=set(failures),failures
        print('Historical defects reproduced:',','.join(failures))
    elif failures:raise SystemExit('Failed: '+','.join(failures))
