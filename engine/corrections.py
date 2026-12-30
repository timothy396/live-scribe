#!/usr/bin/python3
"""Live Scribe: the correction log. One line per thing that was heard wrong, so the same mistakes can be fixed at the source.
  corrections.py add --meeting M --at mm:ss --heard X --meant Y --why CAUSE [--by user|context]
  corrections.py report      what goes wrong most, and wrong words that came back in more than one meeting
CAUSE: sound (a similar-sounding word), missed (words not heard), negation (a lost or added no/not), number, name,
       english (an English word broken), speaker (given to the wrong person), invented (nobody said it)
--by user: the person who was there said so. --by context: worked out from the meeting, nobody confirmed it."""
import argparse,collections,json,os,sys,time
CAUSES=('sound','missed','negation','number','name','english','speaker','invented')
LOG=os.environ.get('LIVESCRIBE_LOG') or os.path.join(os.path.dirname(os.path.abspath(__file__)),'corrections.jsonl')
def rows(): return [json.loads(l) for l in open(LOG,encoding='utf-8') if l.strip()] if os.path.exists(LOG) else []
def add(a):
    r=dict(when=time.strftime('%Y-%m-%d'),meeting=a.meeting.strip(),at=a.at,heard=a.heard.strip(),meant=a.meant.strip(),why=a.why,by=a.by)
    if not r['heard'] and not r['meant']: sys.exit('error: say what was heard or what was meant')
    k=lambda x:(x['meeting'],x['at'],x['heard'],x['meant']); old=rows()
    if any(k(x)==k(r) and x['by'] in (r['by'],'user') for x in old): print('already in the log'); return
    with open(LOG,'a',encoding='utf-8') as f: f.write(json.dumps(r,ensure_ascii=False)+'\n')
    print('logged,',len(old)+1,'in all')
def report(a):
    R=rows()
    if not R: print('The log is empty.'); return
    print('%d corrections from %d meetings, %d confirmed by the user'%(len(R),len({r['meeting'] for r in R}),sum(r['by']=='user' for r in R)))
    for w,n in collections.Counter(r['why'] for r in R).most_common(): print('  %3d  %s   e.g. %s'%(n,w,'; '.join('%s → %s'%(r['heard'] or '(nothing)',r['meant'] or '(nothing)') for r in R if r['why']==w)[:120]))
    P=collections.defaultdict(set)
    for r in R:
        if r['heard'] and r['meant']: P[r['heard'].lower(),r['meant']].add(r['meeting'])
    again=[(k,m) for k,m in P.items() if len(m)>1]
    print('Came back in more than one meeting, so worth adding to the word list if the wrong form is never a real word:' if again else 'No wrong word has come back in a second meeting yet.')
    for (h,m),s in again: print('  %s → %s (%d meetings)'%(h,m,len(s)))
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__,formatter_class=argparse.RawDescriptionHelpFormatter); s=p.add_subparsers(dest='do',required=True)
    q=s.add_parser('add'); q.add_argument('--meeting',required=True); q.add_argument('--at',default=''); q.add_argument('--heard',default=''); q.add_argument('--meant',default=''); q.add_argument('--why',required=True,choices=CAUSES); q.add_argument('--by',default='user',choices=('user','context'))
    s.add_parser('report'); a=p.parse_args(); (add if a.do=='add' else report)(a)
