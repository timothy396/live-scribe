"""Live Scribe: fetch the main listener's model once.   getmodel.py <folder>
A fixed version of Qwen3-ASR 1.7B, already made small for Apple chips. Every file is checked before it is used."""
import sys,os,shutil,hashlib
REPO='moona3k/mlx-qwen3-asr-1.7b-8bit'; REVISION='22c8abe6a6772122dda5905967d7496d1d3e8dd2'
SUMS={'config.json':'2e74a751548b8ad7d7526d29365ad8144c345d8b412b1152d25dc6698452712f','merges.txt':'8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5','quantization_config.json':'964fe0bcf1c9cb41a0a66616e64c2bfcf93bd5581f3abd869b0e72d3dbc66154','tokenizer_config.json':'4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c','vocab.json':'ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910','weights.safetensors':'eba2bdb1ec74f5df99345f9f81492ba551f6b072eedfef564b353ef0dde90bb8'}
def bad(d):
    for f,want in SUMS.items():
        p=os.path.join(d,f)
        if not os.path.exists(p): return f
        h=hashlib.sha256()
        with open(p,'rb') as x:
            for b in iter(lambda:x.read(1<<24),b''): h.update(b)
        if h.hexdigest()!=want: os.remove(p); return f
def main():
    out=os.path.abspath(sys.argv[1]); part=out+'.part'
    if os.path.isdir(out) and not bad(out): print('already there'); return
    from huggingface_hub import snapshot_download
    snapshot_download(REPO,revision=REVISION,local_dir=part,allow_patterns=list(SUMS))
    b=bad(part)
    if b: sys.exit('the download of %s is damaged; run setup again'%b)
    shutil.rmtree(part+'/.cache',ignore_errors=True); shutil.rmtree(out,ignore_errors=True); os.rename(part,out); print('model ready')
if __name__=='__main__': main()
