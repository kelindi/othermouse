#!/usr/bin/env python3
"""Single-purpose signed inbox reader. Never executes prompt text."""
import argparse, base64, datetime, hashlib, hmac, json, os, pathlib, re, secrets, stat, tempfile, uuid, fcntl
ROOT=pathlib.Path.home()/'Library/Application Support/Other Mouse/Spatial Review Preview/Dot Inbox'
MAX=100000
def private_bytes(path,limit):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
    try:
        st=os.fstat(fd)
        if st.st_uid!=os.getuid() or not stat.S_ISREG(st.st_mode) or st.st_mode&0o077 or st.st_size>limit: raise ValueError("unsafe file")
        return os.read(fd,limit+1)
    finally: os.close(fd)
def init(root):
    for d in (root,root/'pending',root/'received',root/'results'):
        d.mkdir(mode=0o700,parents=True,exist_ok=True);d.chmod(0o700)
    key=root/'bridge.key'
    if not key.exists():
        fd=os.open(key,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
        try: os.write(fd,secrets.token_bytes(32))
        finally: os.close(fd)
    if len(private_bytes(key,32))!=32: raise ValueError("invalid key")
def claim(root):
    key=private_bytes(root/'bridge.key',32)
    if len(key)!=32: raise ValueError("invalid key")
    lock=os.open(root/'claim.lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
    try:
        fcntl.flock(lock,fcntl.LOCK_EX)
        for p in sorted((root/'pending').glob('*.json'),key=lambda x:x.stat().st_mtime):
            if not re.fullmatch(r'[A-Fa-f0-9-]{36}\.json',p.name): continue
            try:
                raw=private_bytes(p,MAX)
                env=json.loads(raw)
                payload=base64.b64decode(env['payload'],validate=True)
                if not hmac.compare_digest(hmac.new(key,payload,hashlib.sha256).hexdigest(),env['signature']): continue
                data=json.loads(payload)
                uid=str(uuid.UUID(data['id'])).upper()
                if uid+'.json'!=p.name.upper().replace('.JSON','.json'): continue
                parsed=datetime.datetime.fromisoformat(data['createdAt'].replace('Z','+00:00'))
                age=(datetime.datetime.now(datetime.timezone.utc)-parsed).total_seconds()
                if not 0<=age<=172800 or not isinstance(data['prompt'],str) or not 1<=len(data['prompt'].encode())<=48000: continue
                received=root/'received'/(uid+'.json')
                if received.exists(): continue
                # Atomic claim; no blind retry after claim. The app treats this
                # as received for review, never as completed/executed.
                os.rename(p,received)
                return {'id':uid,'createdAt':data['createdAt'],'prompt':data['prompt']}
            except (ValueError,OSError,KeyError,TypeError,UnicodeError): continue
        return None
    finally: os.close(lock)
def result(root,uid,state,outcome):
    uid=str(uuid.UUID(uid)).upper()
    if state not in {'resolved','blocked','needs_review'} or not outcome.strip() or len(outcome.encode())>12000: raise ValueError("invalid result")
    if not (root/'received'/(uid+'.json')).is_file(): raise ValueError("request not received")
    key=private_bytes(root/'bridge.key',32)
    payload=json.dumps({'id':uid,'state':state,'outcome':outcome},separators=(',',':')).encode()
    env={'payload':base64.b64encode(payload).decode(),'signature':hmac.new(key,payload,hashlib.sha256).hexdigest()}
    fd,tmp=tempfile.mkstemp(dir=root/'results',prefix='result-')
    try:
        with os.fdopen(fd,'w') as f: json.dump(env,f,separators=(',',':'))
        os.chmod(tmp,0o600); os.replace(tmp,root/'results'/(uid+'.json'))
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def tests():
    with tempfile.TemporaryDirectory() as d:
        root=pathlib.Path(d)/'inbox';init(root);key=private_bytes(root/'bridge.key',32)
        uid=str(uuid.uuid4()).upper();body={'id':uid,'createdAt':datetime.datetime.now(datetime.timezone.utc).isoformat(),'prompt':'synthetic: inspect only'}
        payload=json.dumps(body,separators=(',',':')).encode()
        file=root/'pending'/(uid+'.json')
        env={'payload':base64.b64encode(payload).decode(),'signature':'0'*64}
        file.write_text(json.dumps(env));file.chmod(0o600)
        assert claim(root) is None
        env['signature']=hmac.new(key,payload,hashlib.sha256).hexdigest()
        file.write_text(json.dumps(env));file.chmod(0o644)
        assert claim(root) is None
        file.chmod(0o600)
        assert claim(root)['prompt']==body['prompt']
        assert claim(root) is None
        assert (root/'received'/(uid+'.json')).exists()
        result(root,uid,'resolved','Synthetic verified outcome')
        assert (root/'results'/(uid+'.json')).exists()
        print('PASS: signed payload, private file mode, exact UUID, atomic single claim, no execution')
if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('action',choices=['init','status','claim','result','test']);parser.add_argument('--id');parser.add_argument('--state')
    a=parser.parse_args()
    if a.action=='test': tests()
    elif a.action=='init': init(ROOT);print('Private local Dot inbox initialized; no messages sent.')
    elif a.action=='status': print(json.dumps({'ready':len(private_bytes(ROOT/'bridge.key',32))==32,'pending':len(list((ROOT/'pending').glob('*.json')))}))
    elif a.action=='result':
        import sys
        result(ROOT,a.id,a.state,sys.stdin.read(12001));print('Result stored.')
    else: print(json.dumps(claim(ROOT)))
