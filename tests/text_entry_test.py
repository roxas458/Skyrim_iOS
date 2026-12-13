from native_test_toolchain import COMPILER, PLATFORM_FLAGS, LIBRARIES
from pathlib import Path
import os
import subprocess
import tempfile
ROOT=Path(__file__).resolve().parents[1]
# input.c is compiled in as it is: the host reading is the production code against a fake image.
with tempfile.TemporaryDirectory() as temp:
    out=Path(temp)/'text-entry-test'
    subprocess.run([*COMPILER,*PLATFORM_FLAGS,'-O1','-Wall','-Wextra','-I',str(ROOT/'upstream/recomp/host'),'-I',str(ROOT/'ios'),
                    str(ROOT/'tests/text_entry_test.c'),str(ROOT/'upstream/recomp/host/input.c'),*LIBRARIES,'-o',str(out)],check=True)
    # The counter's byte is chosen by FNV_TEXT_FLAG the first time it is read and then kept, so the
    # override is a run of its own.
    env={k:v for k,v in os.environ.items() if not k.startswith('FNV_')}
    print(subprocess.run([str(out)],capture_output=True,text=True,check=True,env=env).stdout,end='',flush=True)
    env['FNV_TEXT_FLAG']='0x01234567'
    print(subprocess.run([str(out),'override'],capture_output=True,text=True,check=True,env=env).stdout,end='',flush=True)
