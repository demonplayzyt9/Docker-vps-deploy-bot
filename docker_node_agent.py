#!/usr/bin/env python3
"""Small authenticated Docker node agent for private Cloudflare Tunnel use.

This deliberately exposes a narrow Docker command allow-list, not a host shell.
"""
import hmac, json, os, re, subprocess, urllib.parse, shutil, signal, time, math
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_KEY = os.environ.get('NODE_API_KEY', '')
PORT = int(os.environ.get('NODE_AGENT_PORT', '8765'))
NODE_NAME = os.environ.get('NODE_NAME', 'Docker Node')
ALLOWED = {'run','start','stop','restart','rm','exec','inspect','ps','update','stats'}
FORBIDDEN = {'--privileged','--device','--mount','-v','--volume','--volumes-from','--cap-add','--cap-drop','--security-opt','--cgroupns','--runtime'}
HOST_NAMESPACE_FLAGS = {'--network','--pid','--ipc','--uts','--userns','--cgroupns'}

def effective_cpu_limit():
    limits=[]
    try:
        n=len(os.sched_getaffinity(0))
        if n>0: limits.append(float(n))
    except (AttributeError,OSError): pass
    try:
        quota,period=open('/sys/fs/cgroup/cpu.max').read().split()
        if quota!='max' and int(quota)>0 and int(period)>0: limits.append(int(quota)/int(period))
    except (OSError,ValueError,IndexError): pass
    for q,p in (('/sys/fs/cgroup/cpu/cpu.cfs_quota_us','/sys/fs/cgroup/cpu/cpu.cfs_period_us'),('/sys/fs/cgroup/cpu,cpuacct/cpu.cfs_quota_us','/sys/fs/cgroup/cpu,cpuacct/cpu.cfs_period_us')):
        try:
            qv,pv=int(open(q).read()),int(open(p).read())
            if qv>0 and pv>0: limits.append(qv/pv)
        except (OSError,ValueError): pass
    return max(0.01,min(limits or [float(os.cpu_count() or 1)]))

def clamp_docker_cpu_args(args):
    args=list(args); cap=effective_cpu_limit()
    i=0
    while i<len(args):
        if args[i]=='--cpus' and i+1<len(args):
            try: args[i+1]=str(min(float(args[i+1]),cap))
            except ValueError: raise ValueError('Invalid --cpus value')
            i+=2; continue
        if args[i].startswith('--cpus='):
            try: args[i]='--cpus='+str(min(float(args[i].split('=',1)[1]),cap))
            except ValueError: raise ValueError('Invalid --cpus value')
        i+=1
    return args

class Handler(BaseHTTPRequestHandler):
    server_version = 'ApolloDockerNode/1.2'
    sys_version = NODE_NAME[:64]
    def reply(self, code, payload):
        body=json.dumps(payload).encode()
        self.send_response(code); self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
    def authorized(self):
        supplied=self.headers.get('X-Node-Key','')
        return hmac.compare_digest(supplied, API_KEY)
    def do_GET(self):
        path=urllib.parse.urlparse(self.path).path
        if not self.authorized(): return self.reply(401,{'ok':False,'error':'unauthorized'})
        if path == '/api/ping': return self.reply(200,{'ok':True,'engine':'docker'})
        if path == '/api/capacity': return self.reply(200,{'ok':True,'cpu_limit':effective_cpu_limit(),'cpu_count':os.cpu_count() or 1})
        if path == '/api/get_host_stats':
            try:
                mem_lines=subprocess.run(['free','-m'],capture_output=True,text=True,timeout=4).stdout.splitlines()
                mem=mem_lines[1].split(); total_mb,used_mb=int(mem[1]),int(mem[2])
                ram=(used_mb/total_mb*100) if total_mb else 0
                mem_h=subprocess.run(['free','-h'],capture_output=True,text=True,timeout=4).stdout.splitlines()[1].split()
                ram_available=mem_h[6] if len(mem_h)>6 else 'Unknown'
                disk_lines=subprocess.run(['df','-h','--output=avail,size,used,pcent','/'],capture_output=True,text=True,timeout=4).stdout.splitlines()
                disk=disk_lines[-1].split() if len(disk_lines)>1 else []
                def cpu_sample():
                    vals=open('/proc/stat').readline().split()[1:]
                    nums=[int(v) for v in vals]; idle=nums[3]+(nums[4] if len(nums)>4 else 0)
                    return sum(nums),idle
                total1,idle1=cpu_sample(); time.sleep(0.12); total2,idle2=cpu_sample()
                cpu=(100.0*(1-(idle2-idle1)/max(1,total2-total1)))
                driver=subprocess.run(['docker','info','--format','{{.Driver}}'],capture_output=True,text=True,timeout=5).stdout.strip() or 'Unknown'
                return self.reply(200,{'cpu':cpu,'ram':ram,'disk':('/'.join(disk[2:4]) if len(disk)>3 else 'Unknown'),'ram_available':ram_available,'disk_available':disk[0] if disk else 'Unknown','disk_total':disk[1] if len(disk)>1 else 'Unknown','cpu_cores':os.cpu_count() or 'Unknown','driver':driver})
            except Exception as exc: return self.reply(500,{'error':str(exc)})
        self.reply(404,{'ok':False,'error':'not found'})
    def do_POST(self):
        if not self.authorized(): return self.reply(401,{'ok':False,'error':'unauthorized'})
        path=urllib.parse.urlparse(self.path).path
        try:
            length=int(self.headers.get('Content-Length','0'))
            if length <= 0 or length > 65536: return self.reply(413,{'ok':False,'error':'invalid request size'})
            payload=json.loads(self.rfile.read(length))
            if path == '/api/port':
                action=payload.get('action'); name=payload.get('container','')
                proto=payload.get('protocol'); host=int(payload.get('host_port',0)); guest=int(payload.get('guest_port',0))
                if not re.fullmatch(r'[a-zA-Z0-9_.-]{1,128}',name) or proto not in ('tcp','udp') or not (1 <= host <= 65535):
                    return self.reply(400,{'ok':False,'error':'invalid port proxy request'})
                safe=re.sub(r'[^A-Za-z0-9_.-]','_',name)
                os.makedirs('/run/apollo-docker-ports',exist_ok=True)
                pidfile=f'/run/apollo-docker-ports/{safe}-{host}-{proto}.pid'
                if action == 'remove':
                    try:
                        pid=int(open(pidfile).read().strip()); os.kill(pid,signal.SIGTERM)
                    except Exception: pass
                    try: os.remove(pidfile)
                    except OSError: pass
                    return self.reply(200,{'ok':True,'output':'proxy removed'})
                if action != 'add' or not (1 <= guest <= 65535): return self.reply(400,{'ok':False,'error':'invalid action/guest port'})
                if shutil.which('socat') is None: return self.reply(500,{'ok':False,'error':'socat is not installed'})
                inspect=subprocess.run(['docker','inspect','-f','{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}',name],capture_output=True,text=True,timeout=8)
                ip=inspect.stdout.strip()
                if inspect.returncode or not re.fullmatch(r'[0-9.]+',ip): return self.reply(404,{'ok':False,'error':'container IP not available'})
                try:
                    pid=int(open(pidfile).read().strip()); os.kill(pid,signal.SIGTERM)
                except Exception: pass
                cmd=['socat',f'TCP-LISTEN:{host},bind=0.0.0.0,reuseaddr,fork',f'TCP:{ip}:{guest}'] if proto=='tcp' else ['socat',f'UDP-RECVFROM:{host},bind=0.0.0.0,reuseaddr,fork',f'UDP:{ip}:{guest}']
                proc=subprocess.Popen(cmd,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
                time.sleep(0.15)
                if proc.poll() is not None: return self.reply(500,{'ok':False,'error':'port may already be in use'})
                open(pidfile,'w').write(str(proc.pid))
                return self.reply(200,{'ok':True,'output':'proxy started'})
            if path == '/api/get_container_stats':
                name=payload.get('container','')
                if not re.fullmatch(r'[a-zA-Z0-9_.-]{1,128}',name): return self.reply(400,{'error':'invalid container name'})
                inspect=subprocess.run(['docker','inspect',name],capture_output=True,text=True,timeout=10)
                if inspect.returncode: return self.reply(404,{'error':'container not found'})
                obj=json.loads(inspect.stdout)[0]
                stats=subprocess.run(['docker','stats','--no-stream','--format','{{.CPUPerc}}|{{.MemUsage}}',name],capture_output=True,text=True,timeout=10).stdout.strip().split('|')
                cpu=float(stats[0].replace('%','')) if stats and stats[0] else 0.0
                mem=stats[1].split('/') if len(stats)>1 else ['0B','0B']
                def mb(v):
                    m=re.match(r'([0-9.]+)([KMGT]i?B)?',v.strip())
                    if not m:return 0
                    return int(float(m.group(1))*{'B':1/1048576,'KB':1/1024,'KIB':1/1024,'MB':1,'MIB':1,'GB':1024,'GIB':1024,'TB':1048576,'TIB':1048576}.get((m.group(2) or 'B').upper(),1))
                used,total=mb(mem[0]),mb(mem[1]) if len(mem)>1 else 0
                state=obj.get('State',{}).get('Status','unknown')
                size=subprocess.run(['docker','inspect','--size','-f','{{.SizeRw}}',name],capture_output=True,text=True,timeout=8)
                disk_used=int(size.stdout.strip() or '0') if size.returncode == 0 else None
                return self.reply(200,{'status':state,'cpu':cpu,'ram':{'used':used,'total':total,'pct':(used/total*100) if total else 0},'disk_used_bytes':disk_used,'disk':'Usage unavailable','uptime':'Use uptime inside VPS'})
            if path != '/api/docker': return self.reply(404,{'ok':False,'error':'not found'})
            args=payload.get('args')
            if not isinstance(args,list) or not args or not all(isinstance(x,str) and len(x)<4096 for x in args):
                return self.reply(400,{'ok':False,'error':'invalid args'})
            if args[0] not in ALLOWED: return self.reply(403,{'ok':False,'error':'operation blocked'})
            if args[0] in {'run','update'}:
                try: args=clamp_docker_cpu_args(args)
                except ValueError as exc: return self.reply(400,{'ok':False,'error':str(exc)})
            unsafe = any(a in FORBIDDEN or any(a.startswith(x+'=') for x in FORBIDDEN if x.startswith('--')) for a in args)
            for index, arg in enumerate(args):
                if arg in HOST_NAMESPACE_FLAGS and index + 1 < len(args) and (args[index+1] == 'host' or args[index+1].startswith('container:')):
                    unsafe = True
                if any(arg.startswith(flag+'=host') or arg.startswith(flag+'=container:') for flag in HOST_NAMESPACE_FLAGS):
                    unsafe = True
            if unsafe:
                return self.reply(403,{'ok':False,'error':'unsafe Docker option blocked'})
            if not re.fullmatch(r'[a-zA-Z0-9_.:-]+',args[0]): return self.reply(400,{'ok':False,'error':'invalid operation'})
            proc=subprocess.run(['docker']+args,capture_output=True,text=True,timeout=110)
            if proc.returncode: return self.reply(400,{'ok':False,'error':(proc.stderr or proc.stdout)[-3000:]})
            return self.reply(200,{'ok':True,'output':proc.stdout.strip() or proc.stderr.strip() or 'ok'})
        except subprocess.TimeoutExpired: return self.reply(504,{'ok':False,'error':'Docker operation timed out'})
        except Exception as exc: return self.reply(500,{'ok':False,'error':str(exc)[:1000]})
    def log_message(self, *_): pass

if __name__ == '__main__':
    if len(API_KEY) < 24: raise SystemExit('NODE_API_KEY must be at least 24 characters')
    ThreadingHTTPServer(('127.0.0.1',PORT),Handler).serve_forever()
