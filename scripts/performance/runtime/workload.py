"""Bounded synthetic styled output with a child-confirmed echo tag on every busy row."""
import sys,termios,threading,time,json,os
from pathlib import Path
audit_root=Path(__file__).parent
if audit_root.stat().st_mode&0o077:audit_root=None
def audit(stage,value=None):
    if audit_root is None:return
    event=dict(stage=stage,uptime=time.monotonic(),value=value)
    fd=os.open(str(audit_root/("child-"+sys.argv[1]+".jsonl")),os.O_WRONLY|os.O_CREAT|os.O_APPEND,0o600)
    try:os.write(fd,(json.dumps(event)+"\n").encode())
    finally:os.close(fd)
busy=sys.argv[1]=="busy";columns=int(sys.argv[2]);lock=threading.Lock();tag=999999
if not 24<=columns<=512:raise SystemExit(2)
settings=termios.tcgetattr(0);settings[3]&=~termios.ECHO;termios.tcsetattr(0,termios.TCSANOW,settings)
def emit(value):
    sys.stdout.write(value);sys.stdout.flush()
if busy:
    def writer():
        start=time.monotonic()
        for index in range(1800000):
            # Never hold the input tag lock across potentially blocking PTY output.
            with lock: current_tag=tag
            text="MH_BUSY_%010d E%06dZ "%(index,current_tag)
            emit("\x1b[%dm"%(31+index%6)+(text+"x"*columns)[:columns-1]+"\x1b[0m\r\n")
            delay=start+(index+1)/1000-time.monotonic()
            if delay>0:time.sleep(delay)
    threading.Thread(target=writer,daemon=True).start()
else:emit("MH_IDLE_READY\r\n")
for line in sys.stdin:
    value=line.strip()
    audit("received",dict(decimal=value.isdecimal(),length=len(value)))
    if not value.isdecimal() or len(value)>6:continue
    with lock: tag=int(value)
    audit("applied",tag)
    if not busy:emit("MH_IDLE_E%06dZ\r\n"%tag)
