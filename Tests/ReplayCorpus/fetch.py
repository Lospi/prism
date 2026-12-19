"""Fetch only selected CC BY excerpts from https://github.com/mdeff/fma via ZIP byte ranges."""
import csv, io, sys, zipfile, concurrent.futures, subprocess, pathlib, random, json
root = pathlib.Path(sys.argv[1])
root.mkdir(exist_ok=True, parents=True)
class Remote(io.RawIOBase):
    def __init__(self, name, length):
        self.name, self.length, self.pos = name, length, 0
        self.cache = {}
    def tell(self): return self.pos
    def seekable(self): return True
    def seek(self, offset, whence=0):
        self.pos = [0,self.pos,self.length][whence]+offset
        return self.pos
    def read(self, n=-1):
        end = self.length if n<0 else min(self.length,self.pos+n)
        if end<=self.pos: return b''
        for start, block in self.cache.items():
            if start<=self.pos and end<=start+len(block):
                data=block[self.pos-start:end-start]
                self.pos=end
                return data
        start=max(0,self.pos-1200000) if end==self.length else self.pos
        stop=min(self.length,max(end,self.pos+4096))
        data=subprocess.check_output(['curl','-fsS','--max-time','100','--retry','3','--max-filesize',str(stop-start),'-r',f'{start}-{stop-1}',f'https://os.unil.cloud.switch.ch/fma/{self.name}.zip'])
        if len(data)!=stop-start: raise IOError('range unsupported')
        self.cache[start]=data
        return self.read(n)
meta=root/'tracks.csv'
if not meta.exists():
    with zipfile.ZipFile(Remote('fma_metadata',358412441)) as z:
        meta.write_bytes(z.read('fma_metadata/tracks.csv'))
with meta.open() as f:
    reader=csv.reader(f)
    fields=list(zip(next(reader),next(reader)))
    next(reader)
    groups={}
    for row in reader:
        d=dict(zip(fields,row))
        if d['set','subset']!='small': continue
        license=d['track','license']
        if license not in ['Attribution','CC0 1.0 Universal','Public Domain']: continue
        groups.setdefault(d['track','genre_top'],[]).append([int(row[0]),d['artist','name'],d['track','title'],license])
print({k:len(v) for k,v in groups.items()},flush=True)
rng=random.Random(44)
for v in groups.values(): rng.shuffle(v)
chosen=[]
while len(chosen)<100:
    if not any(groups.values()): raise ValueError('Insufficient licensed recordings')
    for k,v in sorted(groups.items()):
        if v and len(chosen)<100: chosen.append([*v.pop(),k])
(root/'credits.json').write_text(json.dumps(chosen,indent=2))
archive=Remote('fma_small',7679594875)
with zipfile.ZipFile(archive) as z:
    def fetch(item):
        name='%06d'%item[0]
        out=root/(name+'.mp3')
        if out.exists(): return
        remote=Remote(archive.name,archive.length)
        remote.cache=archive.cache.copy()
        with zipfile.ZipFile(remote) as stream:
            data=stream.read('fma_small/'+name[:3]+'/'+name+'.mp3')
        out.write_bytes(data)
    with concurrent.futures.ThreadPoolExecutor(6) as pool: list(pool.map(fetch,chosen))
