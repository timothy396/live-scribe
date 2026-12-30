#!/usr/bin/python3
"""Live Scribe: help an AI repair a transcript from the context of the meeting (前文後理).
  repair.py packet <turns> --final <final.jsonl> [--live L.txt] [--whisper W.json] --out <folder>
      Cuts the meeting into parts. Every turn comes with what each engine heard at that moment, because a
      garbled word is usually a similar-sounding one, and another engine often caught the right one.
  repair.py check <folder> <repaired transcript>
      Did the repair keep everything? Lists stretches that shrank or grew, numbers lost or new, and words
      that still look garbled, each with its time. Exit 0 when there is nothing left to look at.
<turns> is the checked transcript ([mm:ss] S1: text) or a finished one (**Name** [mm:ss] text).
"""
import difflib,sys,os,re,json,argparse,bisect
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
import crosscheck as c
A=re.compile(r'^\[(\d+):(\d\d)\] ([^:]+): (.*)$'); B=re.compile(r'^\*\*(.+?)\*\* \[(\d+):(\d\d)\] ?(.*)$')
def turns(p):
    out=[]
    for l in open(p,encoding='utf-8'):
        l=l.rstrip('\n'); m=A.match(l)
        if m: out.append(dict(t=int(m[1])*60+int(m[2]),who=m[3],text=m[4])); continue
        m=B.match(l)
        if m: out.append(dict(t=int(m[2])*60+int(m[3]),who=m[1],text=m[4]))
    return out
def ts(s): return '%02d:%02d'%divmod(int(s),60)
def size(t): return len(c.norm(t)[0])
def hearings(final,live,whisper):
    H=[]
    for l in open(final,encoding='utf-8'):
        if not l.startswith('{'): continue
        e=json.loads(l)
        if e.get('type')=='line':
            for k in('text','first','hk','hk2','tw'):
                if e.get(k): H.append((e['start'],e['end'],'qwen' if k=='text' and e.get('main')=='qwen' else k,e[k].strip()))
    if live:
        L=turns(live)
        for i,x in enumerate(L): H.append((max(0,x['t']-size(x['text'])/5),x['t'],'live',x['text']))      # a live line is stamped when it ends
    if whisper:
        for s in json.load(open(whisper,encoding='utf-8',errors='replace'))['transcription']: H.append((s['offsets']['from']/1000,s['offsets']['to']/1000,'whisper',s['text'].strip()))
    return sorted(H)
def differ(a,b):
    # the words two engines disagree on, when they agree on the rest: often the very word that went wrong
    tok=lambda t:re.findall(r"[A-Za-z][A-Za-z']*|\d[\d,.]*|[\u3400-\u9fff]",t); A1,B1=tok(a),tok(b); out=[]
    join=lambda x:re.sub(r'(?<=[\u3400-\u9fff]) | (?=[\u3400-\u9fff])','',' '.join(x)); filler=set('啊呀誒嗯係啦咯呢咁嘅嘛個咧哦喎噶㗎即囉')
    for o,i,j,k,l in difflib.SequenceMatcher(None,[x.lower() for x in A1],[x.lower() for x in B1],False).get_opcodes():
        if o=='equal' or k==l or not set(B1[k:l])-filler: continue
        if j-i>8 or l-k>8: continue
        out.append('%s→%s'%(join(A1[i:j]) or '+',join(B1[k:l])))
    return out
NAME={'text':'main','first':'2nd','hk':'HK','hk2':'HK again','tw':'TW','live':'live','whisper':'whisper'}
def packet(a):
    T=turns(a.turns); H=hearings(a.final,a.live,a.whisper); os.makedirs(a.out,exist_ok=True)
    if not T: sys.exit('no turns found in '+a.turns)
    G=[]                                                    # broken pieces of one speaker's talk are repaired together
    for x in T:
        g=G[-1] if G else None
        if g and g['who']==x['who'] and x['t']-g['t']<=50 and size(g['text'])+size(x['text'])<=230: g['text']+=' / '+x['text']
        else: G.append(dict(x))
    parts=[[]]; n=0
    for i,x in enumerate(G):
        end=next((y['t'] for y in G[i+1:] if y['t']>x['t']),x['t']+15); s=['#%d [%s] %s: %s'%(i+1,ts(x['t']),x['who'],x['text'])]; said={}
        for h0,h1,k,w in H:
            if h1<=x['t'] or h0>=end or size(w)<2 or c.loop(w): continue
            if min(h1,end)-max(h0,x['t'])<.5*min(h1-h0,end-x['t']): continue      # it belongs to a neighbour
            said[k]=(said[k]+' ' if k in said else '')+w
        seen=[x['text']]; shown=set()
        for k in('first','hk2','live','text','hk','tw','whisper'):       # best at Cantonese wording first
            w=said.get(k)
            if not w: continue
            if any(c.cover(w,v)>.72 for v in seen):
                if k in('first','hk2','live'):
                    d=[y for y in differ(x['text'],w) if y not in shown][:14]; shown.update(d)
                    if d: s.append('     %s differs: %s'%(NAME[k],' | '.join(d)))
                continue
            if k in('hk','tw') and len(seen)>1 and size(w)<1.25*max(size(v) for v in seen) and not (c.values(w)-c.values(' '.join(seen))): continue     # written Chinese: only where it heard more
            if k=='whisper' and len(seen)>2 and not (c.values(w)-c.values(' '.join(seen))): continue      # poor at Cantonese: kept for numbers, or when little else is there
            seen.append(w); s.append('     %s: %s'%(NAME[k],w))
        b='\n'.join(s)
        if n+len(b)>a.size and parts[-1]: parts.append([]); n=0
        parts[-1].append(b); n+=len(b)
    for f in os.listdir(a.out):
        if re.fullmatch(r'part \d+\.txt',f): os.remove(os.path.join(a.out,f))
    for i,p in enumerate(parts,1): open(os.path.join(a.out,'part %02d.txt'%i),'w',encoding='utf-8').write('\n'.join(p)+'\n')
    json.dump(dict(turns=T,hearings=[[h0,h1,w,k] for h0,h1,k,w in H]),open(os.path.join(a.out,'packet.json'),'w',encoding='utf-8'),ensure_ascii=False)
    print(json.dumps(dict(turns=len(G),parts=len(parts))))
WORDS=None
MODERN=set('app apps automate automates automated automation backend blog browser chatbot clickable cloud database databases demo demos desktop dashboard download downloads email emails emailed frontend fulfilment google homepage inbox infographic instagram internet iphone kickstarter leaderboard laptop linkedin login microsoft multitask offline online openai outsource outsourced outsourcing pixel pixels podcast podcasts powerpoint programme reformat samsung smartphone software spreadsheet startup startups tesla timeline tiktok upload uploads url video videos webinar website websites wechat whatsapp whiteboard wifi workflow workflows workspace youtube centre centres colour favour labour customize customization optimize optimization standardize visualize prioritize sceptical brainstorm brainstorming keyword keywords expat expats'.split())
def english(w):
    global WORDS
    if WORDS is None:
        WORDS={x.strip().lower() for x in open('/usr/share/dict/words',errors='replace')} if os.path.exists('/usr/share/dict/words') else set()
        if WORDS: WORDS|=MODERN
    w=w.lower()
    if not WORDS or w in WORDS: return True
    us=re.sub(r'is(e|ed|er|ers|es|ing|ation|ations)$',r'iz\1',w)                                            # British spelling
    if us!=w and english(us): return True
    if re.search(r'(iz|at)(ation|ations|ed|ing)$',w) and re.sub(r'(ation|ations|ed|ing)$','e',w) in WORDS: return True
    return any(w.endswith(e) and (w[:-len(e)] in WORDS or w[:-len(e)]+'e' in WORDS or w[:-len(e)]+'y' in WORDS or (len(w)>len(e)+3 and w[-len(e)-1]==w[-len(e)-2] and w[:-len(e)-1] in WORDS)) for e in("s","es","ed","ing","er","ers","ies","ied","ly","n't","'s","'re","'ll","'ve"))
def vanished(P,R,known):
    # English words two different engines agree on that the repair left out: it may have talked itself out of the right word.
    # (Chinese was tried too: most hits were pieces of ordinary phrases, so it is left to the reader.)
    out=[]; H=P['hearings']
    if not H or len(H[0])<4: return out
    f=lambda t:re.sub(r'[^\u3400-\u9fffA-Za-z0-9]','',t).lower(); fam={'hk':'a','hk2':'a','text':'a','tw':'t','first':'s','live':'v','whisper':'w','qwen':'q'}
    for i,x in enumerate(R):
        b=R[i+1]['t'] if i+1<len(R) else x['t']+30; b=min(max(b,x['t']+4),x['t']+75); E={}
        for h0,h1,w,k in H:
            if h1>x['t'] and h0<b and min(h1,b)-max(h0,x['t'])>.5*min(h1-h0,b-x['t']): E.setdefault(fam.get(k,k),[]).append(w)
        E={k:' '.join(v) for k,v in E.items()}; near=f(' '.join(y['text'] for y in R[max(0,i-2):i+3])); got=set()
        for k,t in E.items():
            for w in set(re.findall(r'[A-Za-z]{4,}',t)):
                if (w.lower() in known or english(w)) and w.lower() not in near and sum(re.search(r'\b'+w+r'\b',u,re.I) is not None for u in E.values())>1: got.add(w.lower())
        g=sorted(got); g=[w for w in g if not any(w!=v and w in v for v in g)]
        if g: out.append((x['t'],g))
    return out
def check(a):
    P=json.load(open(os.path.join(a.packet,'packet.json'),encoding='utf-8')); T=P['turns']; R=turns(a.result); out=[]
    raw=open(a.result,encoding='utf-8').read()
    if not R: sys.exit('no turns found: each must look like  **Name** [mm:ss] text')
    known=set()
    if a.terms and os.path.exists(a.terms):
        v=json.load(open(a.terms,encoding='utf-8')); known={w.lower() for g in (v.get('terms') or {}).values() for x in g for w in re.findall(r"[A-Za-z][A-Za-z'&]+",str(x))}
    if a.known and os.path.exists(a.known): known|={w.lower() for w in re.findall(r"[A-Za-z][A-Za-z'&]+",open(a.known,encoding='utf-8').read())}
    if '⟦' in raw: out.append('marks ⟦ ⟧ are still in the file: %d'%raw.count('⟦'))
    last=-1
    for x in R:
        if x['t']<last-2: out.append('[%s] out of order'%ts(x['t']))
        last=max(last,x['t'])
    clean=lambda t: re.sub(r'\(or: .*?\)|\[unclear\]','',t)
    step=120; end=max(T[-1]['t'],R[-1]['t'])+1
    for w0 in range(0,int(end),step):
        i=sum(size(x['text']) for x in T if w0<=x['t']<w0+step); o=sum(size(clean(x['text'])) for x in R if w0<=x['t']<w0+step)
        if i>=60 and o<.55*i: out.append('[%s] about half is gone: %d characters became %d. Was speech dropped or summarised?'%(ts(w0),i,o))
        if o>=60 and o>1.5*max(i,1): out.append('[%s] grew from %d to %d characters. Was something added?'%(ts(w0),i,o))
    big=lambda t:{v[0] for v in c.values(t) if not isinstance(v[0],str) and v[0]>=10}
    for x in R:
        near=' '.join(w for h0,h1,w,*_ in P['hearings'] if h1>=x['t']-20 and h0<=x['t']+75)+' '.join(y['text'] for y in T if abs(y['t']-x['t'])<=75)
        new=big(clean(x['text']))-big(near)
        if new: out.append('[%s] a number no engine heard here: %s'%(ts(x['t']),', '.join('%g'%v for v in sorted(new))))
    for x in T:
        lost={v for v in big(x['text']) if v>=20}-big(' '.join(y['text'] for y in R if x['t']-60<=y['t']<=x['t']+60))
        if lost: out.append('[%s] a number has gone: %s'%(ts(x['t']),', '.join('%g'%v for v in sorted(lost))))
    odd=[]
    for x in R:
        w=[y for y in re.findall(r"[A-Za-z][A-Za-z']+",re.sub(r'\*?\[.*?\]\*?|\(heard.*?\)','',clean(x['text']))) if len(y)>3 and y.lower() not in known and not english(y)]
        if w: odd.append('[%s] not a known word: %s'%(ts(x['t']),', '.join(w)))
    out+=['[%s] two engines heard this and the repair left it out: %s'%(ts(t),'、'.join(g)) for t,g in vanished(P,R,known)]
    out+=odd; print('\n'.join(out) or 'nothing left to look at'); sys.exit(1 if out else 0)
if __name__=='__main__':
    p=argparse.ArgumentParser(); s=p.add_subparsers(dest='do',required=True)
    q=s.add_parser('packet'); q.add_argument('turns'); q.add_argument('--final',required=True); q.add_argument('--live'); q.add_argument('--whisper'); q.add_argument('--out',required=True); q.add_argument('--size',type=int,default=14000)
    q=s.add_parser('check'); q.add_argument('packet'); q.add_argument('result'); q.add_argument('--terms'); q.add_argument('--known',help='the context sheet: its names and terms count as known words')
    a=p.parse_args(); (packet if a.do=='packet' else check)(a)
