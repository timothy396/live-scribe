"""Live Scribe: the main listener for a finished recording (Qwen3-ASR, on this Mac).
  <python of the models folder> listen.py <final.jsonl> --room <room.wav> [--call <call.wav>] --out <new.jsonl>
The first pass still decides who spoke and when. Each turn is heard again here, and the new words become the turn's
text; what the first pass heard stays beside it as "hk", so nothing is lost. A turn this listener fails on keeps its old text."""
import sys,json,re,os,time,wave,argparse
RATE=16000; PAD=.15; LONGEST=45; FILL=set('啊呀吖嗯哦喔噢係咯啦喇囉嘞咩誒欸唉呃嘛㗎噶嘅咁呢')
def size(t): return sum(1 for c in t if c.isalnum() and c not in FILL)
def loop(t):
    s=''.join(c.lower() for c in t if c.isalnum()); return len(s)>=16 and len(set(s[i:i+3] for i in range(len(s)-2)))<len(s)*.35
def hai(t): return re.sub(r'(?<![關体體星科派語母旁世直])系(?![統统列數数主所])','係',t)
def turns(L):
    """Join neighbouring pieces of one voice: the listener does better with whole sentences."""
    out=[]; last={}
    for e in sorted(L,key=lambda e:e['start']):
        p=last.get(e.get('src')); one=p and out and out[-1] is p and p['speaker']==e['speaker'] and p['speaker']!='?' and e['start']-p['end']<1.5 and e['end']-p['start']<=LONGEST
        if one:
            p['end']=max(p['end'],e['end'])
            for k in('text','first','hk','hk2','tw'):
                v=' '.join(x for x in(p.get(k),e.get(k)) if x)
                if v: p[k]=v
        else: p=dict(e); out.append(p); last[e.get('src')]=p
    return out
def merge(e,new):
    """The new words, unless they are empty, stuck in a loop, or clearly miss most of what was said."""
    old=e.get('text') or ''; new=(new or '').strip()
    if not new or loop(new) and not loop(old) or size(old)>=12 and size(new)<.4*size(old): return dict(e,kept='first pass'),False
    return dict(e,text=new,hk=old or e.get('hk') or '',main='qwen'),True
def main():
    p=argparse.ArgumentParser(); p.add_argument('final'); p.add_argument('--room',required=True); p.add_argument('--call'); p.add_argument('--model',required=True); p.add_argument('--out',required=True); a=p.parse_args()
    say=lambda **x:print(json.dumps(x,ensure_ascii=False),flush=True)
    E=[json.loads(l) for l in open(a.final,encoding='utf-8') if l.startswith('{')]; T=turns([e for e in E if e.get('type')=='line']); rest=[e for e in E if e.get('type')!='line']
    say(type='progress',p=0,stage='loading')
    os.environ.setdefault('HF_HUB_OFFLINE','1')
    import numpy as np, mlx.core as mx, mlx_qwen3_asr as q
    from opencc import OpenCC
    cc=OpenCC('s2hk')
    mx.set_default_device(mx.cpu); s=q.Session(a.model); mx.set_default_device(mx.gpu)      # a slow disk must not hold up the graphics chip: it gives up after a few seconds
    def sound(path):
        w=wave.open(path); assert (w.getframerate(),w.getnchannels(),w.getsampwidth())==(RATE,1,2),'unexpected recording format: '+path
        return w
    W={'room':sound(a.room)}
    if a.call and os.path.exists(a.call): W['call']=sound(a.call)
    def cut(e):
        w=W[e.get('src') or 'room']; n=w.getnframes(); i=max(0,int((e['start']-PAD)*RATE)); j=min(n,int((e['end']+PAD)*RATE))
        w.setpos(min(i,n)); return np.frombuffer(w.readframes(max(0,j-i)),np.int16).astype(np.float32)/32768
    t0=time.time(); used=bad=0; out=[]; total=sum(e['end']-e['start'] for e in T) or 1; done=0
    for e in T:
        secs=e['end']-e['start']; new=''
        try:
            x=cut(e)
            if len(x)>=RATE*.3: new=hai(cc.convert(s.transcribe((x,RATE),language='Cantonese',max_new_tokens=int(60+secs*14)).text))
        except KeyError: pass
        except RuntimeError as err:
            bad+=1; print('turn at %.0f s: %s'%(e['start'],err),file=sys.stderr)
            if bad>5: sys.exit('too many failures')
        e,ok=merge(e,new); used+=ok; out.append(e); done+=secs; say(type='progress',p=round(done/total,3),stage='listening')
    tmp=a.out+'.part'
    with open(tmp,'w',encoding='utf-8') as f:
        for e in rest+out: f.write(json.dumps(e,ensure_ascii=False)+'\n')
    os.replace(tmp,a.out); say(type='done',turns=len(T),heard=used,failed=bad,audio=round(total),took=round(time.time()-t0))
if __name__=='__main__': main()
