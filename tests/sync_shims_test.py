"""Compare real pthread/wait behavior before and after the synchronization repair."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

ROOT=Path(__file__).resolve().parents[1]
BASELINE='c533f6e7365088af0fd943c911413fbeccbf5c05'
with tempfile.TemporaryDirectory(prefix='fnv-sync-test-') as temp:
    temp=Path(temp)
    baseline=temp/'baseline.c'
    historical = subprocess.run(['git', 'cat-file', '-e', BASELINE + '^{commit}'],
                                cwd=ROOT, stderr=subprocess.DEVNULL).returncode == 0
    if historical:
        baseline.write_bytes(subprocess.check_output(['git','show',BASELINE+':upstream/recomp/host/shims_sync.c'],cwd=ROOT))
    else:
        print('SKIP: historical synchronization comparison requires commit ' + BASELINE, flush=True)
    compiler = ['xcrun', 'clang'] if sys.platform == 'darwin' else ['cc', '-pthread', '-include', str(ROOT/'tests/linux_time.h')]
    outputs={}
    for name,module in [('historical',baseline),('repaired',ROOT/'upstream/recomp/host/shims_sync.c')]:
        if name == 'historical' and not historical:
            continue
        binary=temp/name
        subprocess.run([*compiler,'-O1','-DRT_CALLTRACE',*(['-DFNV_TEST_DIAGNOSTICS','-DSKYRIM_RUNTIME_REGRESSIONS'] if name=='repaired' else []),'-I',str(ROOT/'upstream/recomp/host'),'-I',str(ROOT/'upstream/recomp'),
                        str(ROOT/'tests/sync_shims_test.c'),str(module),'-o',str(binary)],check=True)
        result=subprocess.run([str(binary)],capture_output=True,text=True,timeout=10)
        print(name+'\n'+result.stdout+result.stderr,flush=True)
        outputs[name]=result
    if historical:
        assert outputs['historical'].returncode==1,'Historical module must demonstrate the regressions'
        for failure in ['wait-all preserves auto-reset signal on timeout','wait-all preserves semaphore count on timeout',
                        'wait-all completes after second event arrives','ExitThread signals and records explicit exit code',
                        'finite wait spans monotonic second boundary']:
            assert 'FAIL: '+failure in outputs['historical'].stdout,failure
    assert outputs['repaired'].returncode==0,'Repaired module must pass every behavior check'
    assert '[sync-snapshot] tid=1 state=present object=0 caller=0x401123' in outputs['repaired'].stderr
    assert 'recent_entries=0x401002,0x401001,0x401000' in outputs['repaired'].stderr
    if not historical and os.getenv('REQUIRE_REFERENCE') == '1':
        raise SystemExit('Missing required historical synchronization fixture')
