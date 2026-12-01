import subprocess
import shutil
import sys
import tempfile
import time
import unittest
from pathlib import Path


HARNESS = r"""
import os,runpy,sys,termios,threading,time
from pathlib import Path
source,root=Path(sys.argv[1]),Path(sys.argv[2])
entered=threading.Event()
class Output:
    def write(self,value):
        entered.set()
        while not (root/'release').exists():time.sleep(.005)
        return len(value)
    def flush(self):pass
class Input:
    first=True
    def __iter__(self):return self
    def __next__(self):
        if self.first:
            self.first=False
            if not entered.wait(2):raise RuntimeError('writer did not enter output')
            (root/'input-ready').touch()
            return '73\n'
        (root/'input-processed').touch()
        raise StopIteration
termios.tcgetattr=lambda fd:[0,0,0,0,0,0,[]]
termios.tcsetattr=lambda *args:None
sys.stdout=Output();sys.stdin=Input();sys.argv=[str(source),'busy','160']
runpy.run_path(str(source),run_name='__main__')
"""


class EchoBackpressureTests(unittest.TestCase):
    def test_arrived_input_is_applied_while_synthetic_output_is_blocked(self):
        source=Path(__file__).resolve().parents[1]/'runtime/workload.py'
        with tempfile.TemporaryDirectory(prefix='echo-lock-') as directory:
            root=Path(directory)
            copied=root/"workload.py"
            shutil.copyfile(source,copied)
            child=subprocess.Popen([sys.executable,'-B','-c',HARNESS,str(copied),str(root)],
                                   stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
            try:
                deadline=time.monotonic()+3
                while not (root/'input-ready').exists() and time.monotonic()<deadline and child.poll() is None:
                    time.sleep(.005)
                self.assertTrue((root/'input-ready').exists(),'Controlled output and arrived-input boundaries were not reached')
                deadline=time.monotonic()+.5
                while not (root/'input-processed').exists() and time.monotonic()<deadline:
                    time.sleep(.005)
                processed=(root/'input-processed').exists()
            finally:
                (root/'release').touch()
                _,error=child.communicate(timeout=3)
            self.assertEqual(child.returncode,0,error.decode(errors='replace'))
            self.assertTrue(processed,'The arrived input waited for a blocked output write to release the shared tag lock')


if __name__=='__main__':unittest.main()
