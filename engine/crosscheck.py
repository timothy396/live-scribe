#!/usr/bin/python3
"""Live Scribe: compare what every engine heard, after the meeting.
  crosscheck.py <final.jsonl> --live <live.txt> [--whisper <whisper.json>] [--terms <vocabulary.json>] --out <checked.txt>
The final pass is the base: it alone decides who spoke and when. Nothing it heard is removed.
  ⟦+ …⟧      words another engine heard here and the base missed
  ⟦or …⟧     another engine heard a different number, name or term here
  lines marked (live) or (whisper): a passage the base missed altogether; the voice is the one speaking then
"""
import sys,json,re,difflib,bisect,argparse
KEEP=re.compile(r'[^\W_]')
FILL=set('啊呀吖嗯哦喔噢係咯啦喇囉嘞咩誒欸唉呃嘛㗎噶嘅咁呢明白好對是的嘩哈哎o k'.replace(' ',''))
CN={c:i for i,c in enumerate('零一二三四五六七八九')}; CN.update({'兩':2,'〇':0}); UNIT={'十':10,'百':100,'千':1000}
BIG={'萬':10**4,'億':10**8}
NUM=re.compile(r'\d[\d,]*(?:\.\d+)?\s*(?:萬|億|千萬|百萬|千|百|%|percent|per cent)?|[零〇一二兩三四五六七八九十廿卅百千萬億]{2,}(?:個半)?|[一二兩三四五六七八九十](?=個|日|年|月|成|倍|次|張|間|條|人)|百分之[零一二三四五六七八九十百]+|\b(?:ten|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred)\b(?:\s*(?:percent|per cent))?',re.I)
EN=dict(ten=10,twenty=20,thirty=30,forty=40,fifty=50,sixty=60,seventy=70,eighty=80,ninety=90,hundred=100)
def cn(t):
    """Spoken Cantonese and Chinese numbers: 百五 is 150, 四五千萬 is 'about 40 million or more'."""
    t=t.replace('廿','二十').replace('卅','三十'); m=re.search(r'([一二三四五六七八])([二三四五六七八九])',t); about=''
    if m and CN[m[2]]==CN[m[1]]+1: t=t.replace(m[0],m[1],1); about='~'
    tot=sec=n=last=0
    for c in t:
        if c in CN: n=CN[c]; last=1 if c in '零〇' else last
        elif c in UNIT: sec+=(n or 1)*UNIT[c]; n=0; last=UNIT[c]
        elif c in BIG: tot=(tot+sec+n)*BIG[c] if (tot+sec+n) else BIG[c]; sec=n=0; last=BIG[c]
    if n and last>=100: n*=last//10
    return tot+sec+n,about
def value(t):
    t=t.strip().lower(); p='%' if re.search(r'%|percent|per cent|百分之',t) else ''
    t=re.sub(r'\s*(%|percent|per cent)|百分之|個半','',t).strip()
    if t in EN: return (EN[t],p)
    m=re.match(r'^(\d[\d,]*(?:\.\d+)?)\s*(千萬|百萬|萬|億|千|百)?$',t)
    if m:
        v=float(m[1].replace(',','') or 0)
        for c in m[2] or '': v*={**UNIT,**BIG}[c]
        return (v,p)
    if len(t)==2 and all(c in CN for c in t) and CN[t[1]]==CN[t[0]]+1: return (CN[t[0]],p+'~')
    if t and all(c in CN for c in t) and len(t)>1: return (t,p)      # 四五, 二零二七: digits read out
    v,about=cn(t); return (v,p+about)
def values(t): return {value(m[0]) for m in NUM.finditer(t)}
# Losing one of these turns a sentence round, so it is marked however short it is. Question forms (係唔係, 有冇) do not count.
ASK=re.compile(r'(.)[唔不]\1|有[冇無沒]有?|[係是]咪|唔該|不過|不如|無論|冇問題|唔好意思')
NEG=re.compile(r"[唔冇無未沒不]|\b(?:not|no|never|without|cannot|\w+n't)\b",re.I)
def negs(t): return len(NEG.findall(ASK.sub(' ',t)))
def norm(t):
    """Letters and characters only, and where each one sits in the text."""
    ix=[i for i,c in enumerate(t) if KEEP.match(c)]; return ''.join(t[i].lower() for i in ix),ix
def content(t): return sum(1 for c in norm(t)[0] if c not in FILL)
def speech(t):
    """Enough said to be worth a line of its own."""
    return sum(1 for c in norm(t)[0] if '\u3400'<=c<='\u9fff' and c not in FILL)>=6 or len(re.findall(r'[A-Za-z]{2,}',t))>=5
def whole(t,at):
    """Never put a mark inside a Latin word or a number."""
    while 0<at<len(t) and re.match(r'[A-Za-z0-9,.]',t[at]) and re.match(r'[A-Za-z0-9,.]',t[at-1]): at+=1
    return at
def loop(t):
    """Engines sometimes repeat one word for ever."""
    s=norm(t)[0]; return len(s)>=16 and len(set(s[i:i+3] for i in range(len(s)-2)))<len(s)*.35
def cover(a,b):
    """How much of a is also in b."""
    a,b=norm(a)[0],norm(b)[0]
    return sum(m.size for m in difflib.SequenceMatcher(None,a,b,False).get_matching_blocks() if m.size>=2)/len(a) if a else 1
def marks(base,alt,terms,only_numbers=False,least=5):
    """What alt heard that base did not: [(place in base, '+' or 'or', words)]"""
    b,bi=norm(base); a,ai=norm(alt); out=[]
    if not a or loop(alt): return out
    ops=[]
    for o in difflib.SequenceMatcher(None,b,a,False).get_opcodes():
        if o[0]=='equal' and o[2]-o[1]>=2: ops.append(['=',*o[1:]]); continue
        if ops and ops[-1][0]=='x': ops[-1][2],ops[-1][4]=o[2],o[4]
        else: ops.append(['x',*o[1:]])
    for k,b0,b1,a0,a1 in ops:
        if k=='=' or a1<=a0: continue
        A=alt[ai[a0]:ai[a1-1]+1]; B=base[bi[b0]:bi[b1-1]+1] if b1>b0 else ''
        at=bi[b1-1]+1 if b1 else 0
        if norm(A)[0]=='八' and norm(B)[0]=='百': continue      # the older engines often hear 百 (hundred) as 八 (eight)
        # a number cut in two by the comparison: look a little wider on both sides
        wide=lambda t,i,p,q: t[i[max(0,p-3)]:i[min(len(i),q+3)-1]+1] if i else ''
        na,nb=values(wide(alt,ai,a0,a1)),values(wide(base,bi,b0,b1))
        big=lambda s:{v for v in s if isinstance(v[0],str) or v[0]>=3 or v[1]}
        said=[t for t in re.findall(r'[A-Za-z][A-Za-z&]+',A) if t.lower() in terms and t.lower() not in base.lower()]
        same=values(A)&nb and content(NUM.sub('',A))<=2      # 50,000,000 against 五千萬
        if not only_numbers and not same and content(A)-content(B)>=least: out.append((at,'+' if content(B)<=2 else 'or',A))
        elif not only_numbers and negs(wide(alt,ai,a0,a1))>negs(wide(base,bi,b0,b1)): out.append((at,'or',wide(alt,ai,a0,a1)))
        elif big(na)-nb and re.search(NUM,A+B) or (said and not only_numbers): out.append((at,'or',A))
    return out
def ts(s): return '%02d:%02d'%divmod(int(s),60)
def check(final,live,whisper,terms):
    L=[dict(e,add=[]) for e in final if e.get('type')=='line']; L.sort(key=lambda e:e['start']); n=dict(turns=len(L),restored=0,differ=0,live=0,whisper=0)
    for e in L:
        seen=[]
        for k in ('first','hk','hk2','tw'):
            if not e.get(k): continue
            # the two Chinese passes write differently from each other: their wording counts only when much longer
            more=k!='first' and content(e[k])>=max(content(e['text'])+10,1.45*content(e['text'])) and not loop(e[k])
            for at,how,w in ([(len(e['text']),'or',e[k])] if more else marks(e['text'],e[k],terms,only_numbers=(k!='first'))):
                if k!='first': at=len(e['text'])
                if any(cover(w,s)>.6 for s in seen): continue
                seen.append(w); e['add'].append((at,how,w)); n['restored' if how=='+' else 'differ']+=1
    full=lambda e:e['text']+' '+' '.join(w for _,_,w in e['add'])
    st=[e['start'] for e in L]; extra=[]
    def near(a,b): return [e for e in L[max(0,bisect.bisect(st,a)-1):bisect.bisect(st,b)] if e['end']>=a]
    def voice(t):
        c=[(max(e['start']-t,t-e['end'],0),e['speaker']) for e in near(t-15,t+15) if e['speaker'] not in '?'] ; return min(c)[1] if c and min(c)[0]<4 else '?'
    def others(a,b): return ' '.join([full(e) for e in near(a,b)]+[x['text'] for x in extra if a<=x['start']<=b])
    for t,w in live:
        if not speech(w) or loop(w): continue
        c=cover(w,others(t-22,t+10))
        if c<.45 and (1-c)*content(w)>=6: extra.append(dict(start=t,speaker=voice(t),src='live',text=w,add=[])); n['live']+=1
    count={}
    for a,b,w in whisper: count[norm(w)[0]]=count.get(norm(w)[0],0)+1
    for a,b,w in whisper:
        if count[norm(w)[0]]>2 or loop(w) or re.search('字幕|訂閱|订阅|謝謝觀看|谢谢观看|點贊',w): continue
        here=others(a-6,b+6)
        if speech(w) and b>a and content(others(a-2,b+2))<.35*content(w): extra.append(dict(start=a,speaker=voice((a+b)/2),src='whisper',text=w,add=[])); n['whisper']+=1; continue
        new={v for v in values(w) if not isinstance(v[0],str) and v[0]>=10}-values(here)
        c=near(a,b)
        if new and c: c[0]['add'].append((len(c[0]['text']),'or',w.strip())); n['differ']+=1
    out=[]
    for e in sorted(L+extra,key=lambda e:e['start']):
        t=e['text']
        for at,how,w in sorted(e['add'],key=lambda x:-x[0]): at=whole(t,at); t=t[:at]+(' ⟦+ ' if how=='+' else ' ⟦or ')+w.strip()+'⟧ '+t[at:]
        tag={'call':' (call)','live':' (live)','whisper':' (whisper)'}.get(e.get('src'),'')
        out.append('[%s] %s%s: %s'%(ts(e['start']),e['speaker'],tag,re.sub(' +',' ',t).strip()))
    return out,n
if __name__=='__main__':
    p=argparse.ArgumentParser(); p.add_argument('final'); p.add_argument('--live'); p.add_argument('--whisper'); p.add_argument('--terms'); p.add_argument('--out',required=True); a=p.parse_args()
    final=[json.loads(l) for l in open(a.final,encoding='utf-8') if l.startswith('{')]
    live=[]
    if a.live:
        for l in open(a.live,encoding='utf-8'):
            m=re.match(r'^\[(\d+):(\d+)\] [^:]*: (.*)$',l.rstrip('\n'))
            if m: live.append((int(m[1])*60+int(m[2]),re.sub(r'\s*⟦heard:.*?⟧|⟨[^⟩]*⟩','',m[3])))
    wh=[]
    if a.whisper:
        try: wh=[(s['offsets']['from']/1000,s['offsets']['to']/1000,s['text']) for s in json.load(open(a.whisper,encoding='utf-8',errors='replace'))['transcription']]
        except Exception as x: print('whisper not used:',x,file=sys.stderr)
    terms=set()
    if a.terms:
        try:
            v=json.load(open(a.terms,encoding='utf-8')); t=v.get('terms') or []; t=t if isinstance(t,list) else [y for z in t.values() for y in (z if isinstance(z,list) else [z])]
            terms={w.lower() for x in t for w in re.findall(r'[A-Za-z][A-Za-z&]+',str(x)) if len(w)>1}
        except Exception as x: print('terms not used:',x,file=sys.stderr)
    out,n=check(final,live,wh,terms)
    open(a.out,'w',encoding='utf-8').write('\n'.join(out)+'\n'); print(json.dumps(n))
